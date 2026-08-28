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
}
