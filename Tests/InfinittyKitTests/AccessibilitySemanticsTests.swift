import AppKit
import XCTest

@testable import InfinittyKit

@MainActor
final class AccessibilitySemanticsTests: XCTestCase {
    func testPreparationPromotesExistingMeaningIntoSharedAccessibilityMetadata() {
        let root = NSView()
        let titled = NSButton(title: "Open Files", target: nil, action: nil)
        let icon = NSButton(title: "", target: nil, action: nil)
        icon.image = NSImage(
            systemSymbolName: "sidebar.left", accessibilityDescription: "Toggle sidebar")
        icon.toolTip = "Show or hide the Files sidebar"
        let search = NSSearchField()
        search.placeholderString = "Search files"
        root.addSubview(titled)
        root.addSubview(icon)
        root.addSubview(search)

        AppAccessibilitySemantics.prepare(root: root)

        XCTAssertEqual(titled.accessibilityLabel(), "Open Files")
        XCTAssertEqual(icon.accessibilityLabel(), "Toggle sidebar")
        XCTAssertEqual(icon.accessibilityHelp(), "Show or hide the Files sidebar")
        XCTAssertEqual(search.accessibilityLabel(), "Search files")
        XCTAssertNotNil(titled.identifier)
        XCTAssertNotNil(icon.identifier)
        XCTAssertNotNil(search.identifier)
        XCTAssertTrue(AppAccessibilitySemantics.audit(root: root).isComplete)
    }

    func testAuditRejectsAnonymousInteractiveControls() {
        let root = NSView()
        root.addSubview(NSButton(title: "", target: nil, action: nil))

        let report = AppAccessibilitySemantics.audit(root: root)

        XCTAssertFalse(report.isComplete)
        XCTAssertEqual(report.interactiveCount, 1)
        XCTAssertEqual(report.namedCount, 0)
        XCTAssertEqual(report.identifiedCount, 0)
        XCTAssertEqual(report.issues.count, 2)
    }

    func testAuditIgnoresHiddenAnonymousControlsUntilTheyBecomeVisible() {
        let root = NSView()
        let hidden = NSButton(title: "", target: nil, action: nil)
        hidden.isHidden = true
        root.addSubview(hidden)

        XCTAssertTrue(AppAccessibilitySemantics.audit(root: root).isComplete)

        hidden.isHidden = false
        XCTAssertFalse(AppAccessibilitySemantics.audit(root: root).isComplete)
    }

    func testOutlineDisclosureGetsItsItemNameFromTheRow() {
        let row = NSTableRowView()
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "Applications")
        cell.addSubview(label)
        row.addSubview(cell)
        let disclosure = NSButton(title: "", target: nil, action: nil)
        row.addSubview(disclosure)

        let report = AppAccessibilitySemantics.audit(root: row)

        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(
            disclosure.accessibilityLabel(), "Expand or collapse Applications")
        XCTAssertNotNil(disclosure.identifier)
    }

    func testBuiltInVoiceAndChatChromeSatisfiesTheSharedControlContract() {
        let mainTabs = TerminalTabStripView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        mainTabs.update(titles: ["Workspace", "Logs"], selectedIndex: 0)

        let quickTabs = QuickTerminalTabStripView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 38))
        quickTabs.update(titles: ["Terminal", "Tests"], selectedIndex: 0)

        let palette = TabCommandPaletteViewController(
            titles: ["Workspace", "Logs"], selectedIndex: 0)
        palette.loadView()

        for (name, root) in [
            ("main tab strip", mainTabs),
            ("quick terminal tab strip", quickTabs),
            ("tab command palette", palette.view),
        ] {
            let report = AppAccessibilitySemantics.audit(root: root)
            let failures = report.issues.map { "\($0.path): \($0.reason)" }
            XCTAssertTrue(
                report.isComplete,
                "\(name): \(failures)")
            XCTAssertGreaterThan(report.interactiveCount, 0, name)
        }
    }
}
