import AppKit
import XCTest

@testable import InfinittyKit

final class ProjectFolderSwitchPromptTests: XCTestCase {
    func testConnectedFolderChoiceIsMirroredAndChoosingEitherToastDismissesBoth() throws {
        let terminal = TerminalView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        terminal.paneHeader.title = "Terminal"
        let files = UtilityPaneView(
            kind: .files, contentView: NSView(), background: .black)
        files.frame = terminal.frame
        files.paneHeader.title = "Files"
        var selectedChoices: [Int] = []

        showPairedProjectFolderSwitchPrompt(
            first: terminal,
            second: files,
            choices: [
                ProjectFolderSwitchChoice(
                    title: "Use Files", path: "/tmp/Files Project"),
                ProjectFolderSwitchChoice(
                    title: "Use Terminal", path: "/tmp/Terminal Project"),
            ]
        ) { choice in
            selectedChoices.append(choice)
            return true
        }

        let terminalPrompt = try XCTUnwrap(
            terminal.projectFolderSwitchPromptForTesting)
        let filesPrompt = try XCTUnwrap(
            files.projectFolderSwitchPromptForTesting)
        XCTAssertEqual(
            terminalPrompt.messageForTesting,
            "Folder driver:")
        XCTAssertEqual(
            terminalPrompt.accessibilityLabel(),
            "Which pane drives the current folder?")
        XCTAssertEqual(
            terminalPrompt.choiceTitlesForTesting,
            ["Use Files", "Use Terminal"])
        XCTAssertEqual(
            filesPrompt.choiceTitlesForTesting,
            ["Use Files", "Use Terminal"])

        filesPrompt.chooseForTesting(1)

        XCTAssertEqual(selectedChoices, [1])
        XCTAssertNil(terminal.projectFolderSwitchPromptForTesting)
        XCTAssertNil(files.projectFolderSwitchPromptForTesting)
        terminalPrompt.chooseForTesting(0)
        XCTAssertEqual(selectedChoices, [1])
    }

    func testRejectingPairedFolderChoiceKeepsBothToastsVisible() throws {
        let terminal = TerminalView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        let files = UtilityPaneView(
            kind: .files, contentView: NSView(), background: .black)

        showPairedProjectFolderSwitchPrompt(
            first: terminal,
            second: files,
            choices: [
                ProjectFolderSwitchChoice(
                    title: "Use Files", path: "/tmp/Busy Project")
            ]
        ) { _ in false }

        let terminalPrompt = try XCTUnwrap(
            terminal.projectFolderSwitchPromptForTesting)
        let filesPrompt = try XCTUnwrap(
            files.projectFolderSwitchPromptForTesting)
        terminalPrompt.chooseForTesting(0)

        XCTAssertNotNil(terminal.projectFolderSwitchPromptForTesting)
        XCTAssertNotNil(files.projectFolderSwitchPromptForTesting)
        XCTAssertEqual(
            terminalPrompt.messageForTesting,
            "Could not switch to /tmp/Busy Project. Finish the active process and try again.")
        XCTAssertEqual(
            filesPrompt.messageForTesting,
            terminalPrompt.messageForTesting)
    }

    func testDismissingEitherPairedFolderToastDismissesBoth() throws {
        let terminal = TerminalView(frame: .zero)
        let files = UtilityPaneView(
            kind: .files, contentView: NSView(), background: .black)

        showPairedProjectFolderSwitchPrompt(
            first: terminal,
            second: files,
            choices: [
                ProjectFolderSwitchChoice(title: "Use Files", path: "/tmp")
            ]
        ) { _ in true }

        try XCTUnwrap(files.projectFolderSwitchPromptForTesting)
            .dismissForTesting()

        XCTAssertNil(terminal.projectFolderSwitchPromptForTesting)
        XCTAssertNil(files.projectFolderSwitchPromptForTesting)
    }

    func testPairedFolderChoiceFitsWithoutOverlapInANarrowPane() throws {
        let chat = UtilityPaneView(
            kind: .chat, contentView: NSView(), background: .black)
        let files = UtilityPaneView(
            kind: .files, contentView: NSView(), background: .black)
        chat.frame = NSRect(x: 0, y: 0, width: 320, height: 360)
        files.frame = chat.frame

        showPairedProjectFolderSwitchPrompt(
            first: chat,
            second: files,
            choices: [
                ProjectFolderSwitchChoice(
                    title: "Use Files", path: "/tmp/Files Project"),
                ProjectFolderSwitchChoice(
                    title: "Use Terminal", path: "/tmp/Terminal Project"),
            ]
        ) { _ in true }
        chat.layoutSubtreeIfNeeded()
        files.layoutSubtreeIfNeeded()

        XCTAssertTrue(try XCTUnwrap(
            chat.projectFolderSwitchPromptForTesting).controlsFitForTesting)
        XCTAssertTrue(try XCTUnwrap(
            files.projectFolderSwitchPromptForTesting).controlsFitForTesting)
    }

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
