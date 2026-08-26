import AppKit
import XCTest
@testable import InfinittyKit

final class VoiceExperienceTests: XCTestCase {
    @MainActor
    func testFloatingCursorDefaultsOnAndHonorsOptOut() throws {
        let suite = "VoiceExperienceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettingsStore(defaults: defaults)

        XCTAssertTrue(settings.cursorEnabled)
        settings.cursorEnabled = false
        XCTAssertFalse(settings.cursorEnabled)
    }

    func testVoiceCatalogCoversScreenComputerFilesBrowserAndAgents() {
        let definitionNames = VoiceToolCatalog.definitions.compactMap { $0["name"] as? String }
        XCTAssertEqual(definitionNames, VoiceToolCatalog.names)
        XCTAssertEqual(
            Set(VoiceToolCatalog.names),
            Set([
                "screen_context", "point_at", "annotate_screen", "clear_annotations",
                "click_element", "click_at", "type_text", "press_key", "scroll",
                "open_app", "open_url", "browser_action", "open_folder", "create_file",
                "list_panes", "get_context", "start_agent", "list_agents",
                "agent_status", "message_agent", "stop_agent", "execute_command",
            ]))
    }

    func testAgentLaunchResolverAcceptsOnlyInstalledNamedProviders() throws {
        let available: [ProviderAvailability] = [
            ProviderAvailability(
                provider: .codex, isAvailable: true, statusLabel: "Detected",
                detail: "test", executableURL: URL(fileURLWithPath: "/opt/bin/codex")),
            ProviderAvailability(
                provider: .claude, isAvailable: false, statusLabel: "Missing",
                detail: "test", executableURL: nil),
        ]

        let codex = try VoiceAgentLaunchResolver.resolve("openai", availability: available)
        XCTAssertEqual(codex.provider, .codex)
        XCTAssertEqual(codex.executableURL.path, "/opt/bin/codex")
        XCTAssertThrowsError(
            try VoiceAgentLaunchResolver.resolve("claude", availability: available))
        XCTAssertThrowsError(
            try VoiceAgentLaunchResolver.resolve("codex; touch /tmp/no", availability: available))
    }

    func testAgentLaunchCommandsUseProviderSpecificPromptModes() {
        func command(_ provider: InfinittyAIProvider) -> String {
            VoiceAgentLaunchSpec(
                provider: provider,
                executableURL: URL(fileURLWithPath: "/opt/bin/agent"))
                .command(work: "Fix today's build")
        }

        XCTAssertEqual(command(.codex), "'/opt/bin/agent' 'Fix today'\\''s build'")
        XCTAssertEqual(command(.claude), "'/opt/bin/agent' 'Fix today'\\''s build'")
        XCTAssertEqual(
            command(.opencode),
            "'/opt/bin/agent' run --interactive 'Fix today'\\''s build'")
    }

    @MainActor
    func testParkedAgentLifecycleAndLookup() throws {
        let store = VoiceAgentDockStore()
        var sent = ""
        var stopped = false
        let first = store.park(
            agentName: "Codex", task: "Fix the build",
            binding: .init(
                message: { sent = $0 },
                stop: { stopped = true }))
        let second = store.park(agentName: "Claude", task: "Review the diff")

        store.update(first, status: .running, detail: "Running tests")
        store.update(second, status: .done, detail: "Review complete")

        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.item(matching: "codex")?.id, first)
        XCTAssertEqual(store.item(matching: first.uuidString)?.status, .running)
        XCTAssertTrue(store.summary().contains("Running tests"))
        XCTAssertTrue(store.summary().contains("Review complete"))

        try store.send("Run the focused test", to: first)
        XCTAssertEqual(sent, "Run the focused test")
        XCTAssertEqual(store.item(matching: first.uuidString)?.detail, "Follow-up sent")
        XCTAssertThrowsError(try store.send("This must not reach a shell", to: second))
        XCTAssertThrowsError(try store.requireItem(matching: "  "))
        XCTAssertThrowsError(try store.stop(second))

        try store.stop(first)
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.item(matching: first.uuidString)?.status, .stopped)

        store.dismiss(second)
        XCTAssertEqual(store.items.map(\.id), [first])
    }

    func testComputerControlRejectsAmbiguousKeysAndUnknownModifiers() {
        XCTAssertThrowsError(try VoiceComputerInput.pressKey("deleteEverything", modifiers: []))
        XCTAssertThrowsError(try VoiceComputerInput.pressKey("a", modifiers: ["hyper"]))
    }

    func testScreenshotTargetMapsThroughWindowBounds() {
        let capture = VoiceScreenCapture(
            imageData: Data(),
            window: VoiceComputerUseWindowInfo(
                id: 9, pid: 42, owner: "Safari", name: "Example",
                quartzBounds: CGRect(x: 100, y: 60, width: 800, height: 600)),
            pixelSize: CGSize(width: 1600, height: 1200))
        let target = capture.quartzTarget(
            pixelRect: CGRect(x: 400, y: 300, width: 320, height: 240),
            label: "Options")

        XCTAssertEqual(target.quartzRect.origin.x, 300, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.origin.y, 210, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.width, 160, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.height, 120, accuracy: 0.001)
        XCTAssertEqual(target.label, "Options")
    }

    func testFileCreationRefusesOverwriteUnlessExplicit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "first", baseDirectory: root,
            overwrite: false)
        XCTAssertEqual(try String(contentsOf: created), "first")
        XCTAssertThrowsError(try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "second", baseDirectory: root,
            overwrite: false))
        _ = try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "second", baseDirectory: root,
            overwrite: true)
        XCTAssertEqual(try String(contentsOf: created), "second")
    }
}
