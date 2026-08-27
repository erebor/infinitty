import AppKit

struct AppAccessibilityCoverageIssue: Equatable, Sendable {
    let viewType: String
    let path: String
    let reason: String
}

struct AppAccessibilityCoverageReport: Equatable, Sendable {
    let interactiveCount: Int
    let namedCount: Int
    let identifiedCount: Int
    let issues: [AppAccessibilityCoverageIssue]

    var isComplete: Bool {
        namedCount == interactiveCount
            && identifiedCount == interactiveCount
            && issues.isEmpty
    }

    var dictionary: [String: Any] {
        [
            "scope": "visible_native_controls",
            "consumers": ["voice", "chat", "voiceover", "ui_automation"],
            "complete": isComplete,
            "interactiveCount": interactiveCount,
            "namedCount": namedCount,
            "identifiedCount": identifiedCount,
            "issues": issues.map {
                ["viewType": $0.viewType, "path": $0.path, "reason": $0.reason]
            },
        ]
    }
}

/// One semantic contract for VoiceOver, voice/Chat element targeting, and UI
/// automation. AppKit often has enough information spread across a title,
/// symbol description, placeholder, or tooltip but no explicit accessibility
/// name. This normalizer makes that meaning explicit and gives every live
/// interactive control a deterministic identifier.
@MainActor
enum AppAccessibilitySemantics {
    private static var observers: [NSObjectProtocol] = []

    static func installWindowPreparation() {
        guard observers.isEmpty else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { notification in
                guard let window = notification.object as? NSWindow else { return }
                Task { @MainActor in prepare(window: window) }
            })
        }
        DispatchQueue.main.async { prepareAllVisibleWindows() }
    }

    static func prepareAllVisibleWindows() {
        for window in NSApp.windows where window.isVisible {
            prepare(window: window)
        }
    }

    static func prepare(window: NSWindow) {
        guard let root = window.contentView else { return }
        prepare(root: root, path: "window")
    }

    static func prepare(root: NSView) {
        prepare(root: root, path: "root")
    }

    static func auditVisibleWindows() -> AppAccessibilityCoverageReport {
        prepareAllVisibleWindows()
        var interactive = 0
        var named = 0
        var identified = 0
        var issues: [AppAccessibilityCoverageIssue] = []
        let windows = NSApp.windows.filter(\.isVisible)
        for (index, window) in windows.enumerated() {
            guard let root = window.contentView else { continue }
            audit(
                root, path: "window[\(index)]", ancestorHidden: false,
                interactive: &interactive, named: &named,
                identified: &identified, issues: &issues)
        }
        return AppAccessibilityCoverageReport(
            interactiveCount: interactive, namedCount: named,
            identifiedCount: identified, issues: issues)
    }

    static func audit(root: NSView) -> AppAccessibilityCoverageReport {
        prepare(root: root)
        var interactive = 0
        var named = 0
        var identified = 0
        var issues: [AppAccessibilityCoverageIssue] = []
        audit(
            root, path: "root", ancestorHidden: false,
            interactive: &interactive, named: &named,
            identified: &identified, issues: &issues)
        return AppAccessibilityCoverageReport(
            interactiveCount: interactive, namedCount: named,
            identifiedCount: identified, issues: issues)
    }

    static func semanticLabel(for view: NSView) -> String? {
        if let value = clean(view.accessibilityLabel()) { return value }
        if let value = clean(view.accessibilityTitle()) { return value }
        if let button = view as? NSButton {
            if let value = clean(button.title), !isSymbolOnly(value) { return value }
            if let value = clean(button.image?.accessibilityDescription) { return value }
            if let value = clean(button.toolTip) { return value }
            if let row = ancestor(of: button, type: NSTableRowView.self),
               let itemName = firstStaticText(in: row, excluding: button) {
                return "Expand or collapse \(itemName)"
            }
        }
        if let segmented = view as? NSSegmentedControl {
            let labels = (0..<segmented.segmentCount).compactMap {
                clean(segmented.label(forSegment: $0))
            }
            if !labels.isEmpty { return labels.joined(separator: ", ") }
        }
        if let popup = view as? NSPopUpButton,
           let value = clean(popup.titleOfSelectedItem ?? popup.title) {
            return value
        }
        if let field = view as? NSTextField {
            if let value = clean(field.placeholderString) { return value }
            if field.isEditable, let value = clean(field.stringValue) { return value }
        }
        if let value = clean(view.toolTip) { return value }
        return nil
    }

    private static func prepare(root: NSView, path: String) {
        if isInteractive(root), let label = semanticLabel(for: root) {
            if clean(root.accessibilityLabel()) == nil {
                root.setAccessibilityLabel(label)
            }
            if clean(root.accessibilityHelp()) == nil,
               let help = clean(root.toolTip), help != label {
                root.setAccessibilityHelp(help)
            }
            if root.identifier == nil {
                root.identifier = NSUserInterfaceItemIdentifier(
                    "infinitty.\(slug(label)).\(path.replacingOccurrences(of: "[", with: ".").replacingOccurrences(of: "]", with: ""))")
            }
        }
        for (index, child) in root.subviews.enumerated() {
            prepare(root: child, path: "\(path)[\(index)]")
        }
    }

    private static func audit(
        _ view: NSView,
        path: String,
        ancestorHidden: Bool,
        interactive: inout Int,
        named: inout Int,
        identified: inout Int,
        issues: inout [AppAccessibilityCoverageIssue]
    ) {
        let hidden = ancestorHidden || view.isHidden || view.alphaValue <= 0.05
        if !hidden, isInteractive(view) {
            interactive += 1
            if semanticLabel(for: view) != nil {
                named += 1
            } else {
                issues.append(AppAccessibilityCoverageIssue(
                    viewType: String(describing: type(of: view)), path: path,
                    reason: "Interactive control has no accessible name."))
            }
            if clean(view.identifier?.rawValue) != nil {
                identified += 1
            } else {
                issues.append(AppAccessibilityCoverageIssue(
                    viewType: String(describing: type(of: view)), path: path,
                    reason: "Interactive control has no accessibility identifier."))
            }
        }
        for (index, child) in view.subviews.enumerated() {
            audit(
                child, path: "\(path)[\(index)]", ancestorHidden: hidden,
                interactive: &interactive, named: &named,
                identified: &identified, issues: &issues)
        }
    }

    private static func isInteractive(_ view: NSView) -> Bool {
        guard let control = view as? NSControl, control.isEnabled else { return false }
        if let field = control as? NSTextField {
            return field.isEditable || field is NSSearchField
        }
        if control is NSButton || control is NSSegmentedControl
            || control is NSPopUpButton || control is NSSlider {
            return true
        }
        return control.action != nil
    }

    private static func ancestor<T: NSView>(
        of view: NSView, type: T.Type
    ) -> T? {
        var current = view.superview
        while let candidate = current {
            if let match = candidate as? T { return match }
            current = candidate.superview
        }
        return nil
    }

    private static func firstStaticText(
        in root: NSView, excluding excluded: NSView
    ) -> String? {
        if root !== excluded, let field = root as? NSTextField,
           !field.isEditable, let value = clean(field.stringValue) {
            return value
        }
        for child in root.subviews {
            if let value = firstStaticText(in: child, excluding: excluded) {
                return value
            }
        }
        return nil
    }

    private static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private static func isSymbolOnly(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.union(.letters).contains($0) == false
        }
    }

    private static func slug(_ value: String) -> String {
        let pieces = value.lowercased().unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? Character(String($0)) : "-"
        }
        let raw = String(pieces)
        return raw.split(separator: "-").joined(separator: "-").prefix(64).description
    }
}
