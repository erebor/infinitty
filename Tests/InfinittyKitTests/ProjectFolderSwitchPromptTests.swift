import AppKit
import XCTest

@testable import InfinittyKit

final class ProjectFolderSwitchPromptTests: XCTestCase {
    func testTerminalPromptOffersTheChosenPathAndSwitchesOnce() throws {
        let terminal = TerminalView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        let window = NSWindow(
            contentRect: terminal.bounds, styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView = terminal
        terminal.layoutSubtreeIfNeeded()
        var acceptedPaths: [String] = []
        let path = "/tmp/Example Project"

        terminal.showProjectFolderSwitchPrompt(path: path) {
            acceptedPaths.append(path)
            return true
        }

        let prompt = try XCTUnwrap(
            terminal.projectFolderSwitchPromptForTesting)
        terminal.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            prompt.messageForTesting,
            "Switch this pane to /tmp/Example Project?")
        XCTAssertEqual(prompt.pathForTesting, path)
        XCTAssertEqual(prompt.frame.height, 34, accuracy: 0.5)
        XCTAssertEqual(
            prompt.frame.maxY,
            terminal.paneHeader.frame.minY - 4,
            accuracy: 0.5)
        XCTAssertEqual(
            prompt.accessibilityLabel(),
            "Switch this pane to /tmp/Example Project?")

        prompt.acceptForTesting()

        XCTAssertEqual(acceptedPaths, [path])
        XCTAssertNil(terminal.projectFolderSwitchPromptForTesting)
        prompt.acceptForTesting()
        XCTAssertEqual(acceptedPaths, [path])
    }

    func testNewProjectPromptReplacesThePreviousPrompt() throws {
        let chat = UtilityPaneView(
            kind: .chat, contentView: NSView(), background: .black)

        chat.showProjectFolderSwitchPrompt(path: "/tmp/First") { true }
        chat.showProjectFolderSwitchPrompt(path: "/tmp/Second") { true }

        let prompt = try XCTUnwrap(chat.projectFolderSwitchPromptForTesting)
        XCTAssertEqual(prompt.pathForTesting, "/tmp/Second")
        XCTAssertEqual(
            chat.subviews.filter { $0 is ProjectFolderSwitchPromptView }.count,
            1)
    }

    func testRejectedSwitchStaysVisibleWithAUsefulReason() throws {
        let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        terminal.showProjectFolderSwitchPrompt(path: "/tmp/Busy") { false }
        let prompt = try XCTUnwrap(terminal.projectFolderSwitchPromptForTesting)

        prompt.acceptForTesting()

        XCTAssertNotNil(terminal.projectFolderSwitchPromptForTesting)
        XCTAssertEqual(
            prompt.messageForTesting,
            "Finish the active process before switching to /tmp/Busy.")
    }

    func testPromptCanBeDismissed() {
        let chat = UtilityPaneView(
            kind: .chat, contentView: NSView(), background: .black)
        chat.showProjectFolderSwitchPrompt(path: "/tmp/Keep") { true }

        chat.projectFolderSwitchPromptForTesting?.dismissForTesting()

        XCTAssertNil(chat.projectFolderSwitchPromptForTesting)
    }
}
