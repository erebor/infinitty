import AIElementsUI
import AppKit
import SwiftUI
import XCTest
@testable import InfinittyKit

final class ComposerBashModeTests: XCTestCase {
    func testBangAtStartActivatesBashMode() {
        XCTAssertTrue(ComposerBashMode.isActive("!"))
        XCTAssertTrue(ComposerBashMode.isActive("!ls"))
        XCTAssertTrue(ComposerBashMode.isActive("! echo hi"))
        XCTAssertFalse(ComposerBashMode.isActive(""))
        XCTAssertFalse(ComposerBashMode.isActive("ls"))
        XCTAssertFalse(ComposerBashMode.isActive(" !ls"))
        XCTAssertFalse(ComposerBashMode.isActive("/ls"))
    }

    func testCommandStripsTheBangAndSurroundingSpace() {
        XCTAssertEqual(ComposerBashMode.command(in: "!ls -la"), "ls -la")
        XCTAssertEqual(ComposerBashMode.command(in: "!  pwd"), "pwd")
        XCTAssertEqual(ComposerBashMode.command(in: "!"), "")
        XCTAssertEqual(ComposerBashMode.command(in: "!   "), "")
        XCTAssertNil(ComposerBashMode.command(in: "ls"))
        XCTAssertNil(ComposerBashMode.command(in: ""))
    }

    func testRunReturnsStdoutFromZsh() {
        let result = ComposerBashMode.run(
            command: "echo infinitty-bash-ok",
            cwd: FileManager.default.currentDirectoryPath)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(
            result.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            "infinitty-bash-ok")
        XCTAssertTrue(result.displayText.contains("infinitty-bash-ok"))
    }

    func testRunUsesTheRequestedWorkingDirectory() {
        let cwd = "/tmp"
        let result = ComposerBashMode.run(command: "pwd", cwd: cwd, timeout: 2)
        XCTAssertTrue(result.succeeded, result.displayText)
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(
            output == "/tmp" || output == "/private/tmp" || output.hasSuffix("/tmp"),
            "pwd was \(output)")
    }

    func testRunSurfacesANonZeroExit() {
        let result = ComposerBashMode.run(
            command: "exit 7",
            cwd: FileManager.default.currentDirectoryPath)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertTrue(result.displayText.contains("exit 7"))
    }

    func testBangSubmitRunsBashInChatAndSkipsTheModel() {
        var modelCalls = 0
        let assistant = PetAssistant(
            config: AppConfig(),
            requestRunner: { _, _, _, done in
                modelCalls += 1
                done("should not run", [], nil)
            })

        assistant.submitFromControl("!echo infinitty-bash-ok")

        let outputArrived = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                assistant.controlState().threads.first?.messages.contains {
                    $0.role == "Assistant" && $0.text.contains("infinitty-bash-ok")
                } == true
            },
            object: nil)
        wait(for: [outputArrived], timeout: 2)

        XCTAssertEqual(modelCalls, 0)
        let texts = assistant.controlState().threads.first?.messages.map(\.text) ?? []
        XCTAssertTrue(texts.contains("!echo infinitty-bash-ok"))
        XCTAssertFalse(texts.contains { $0.contains("No terminal attached") })
        XCTAssertFalse(texts.contains { $0.contains("Sent to terminal") })
    }

    func testBangSubmitWithoutACommandStaysOffTheModel() {
        var modelCalls = 0
        let assistant = PetAssistant(
            config: AppConfig(),
            requestRunner: { _, _, _, done in
                modelCalls += 1
                done("should not run", [], nil)
            })

        assistant.submitFromControl("!")

        XCTAssertEqual(modelCalls, 0)
        let texts = assistant.controlState().threads.first?.messages.map(\.text) ?? []
        XCTAssertTrue(texts.contains("Type a shell command after !"))
    }

    @MainActor
    func testTypingBangKeepsComposerFirstResponder() {
        let model = AIAssistantPanelModel()
        let runState = AssistantRunPresentationState()
        let host = NSHostingView(
            rootView: TitermAssistantPanel(
                model: model,
                runState: runState,
                chrome: AIAssistantPanelChrome(
                    showsHeader: false,
                    topBarPlacement: .external,
                    rosterPresentation: .menu,
                    density: .compact)))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 520)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        XCTAssertTrue(
            poll { firstTextView(in: host) != nil },
            "composer NSTextView should attach")
        guard let editor = firstTextView(in: host) else { return }

        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)

        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))

        let kept = poll {
            guard let current = window.firstResponder as? NSTextView else {
                return false
            }
            return current.isDescendant(of: host)
        }
        XCTAssertTrue(
            kept,
            "typing ! in Chat must leave first responder on the composer, not the terminal")
        XCTAssertTrue(
            model.input.hasPrefix("!")
                || (window.firstResponder as? NSTextView)?.string.hasPrefix("!") == true)
    }

    private func firstTextView(in root: NSView) -> NSTextView? {
        if let textView = root as? NSTextView { return textView }
        for child in root.subviews {
            if let found = firstTextView(in: child) { return found }
        }
        return nil
    }

    private func poll(
        timeout: TimeInterval = 1.0,
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.01)))
        } while Date() < deadline
        return condition()
    }
}
