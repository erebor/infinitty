import AppKit
import XCTest

@testable import InfinittyKit

final class SettingsIdleCPUTests: XCTestCase {

    /// Regression: the Voice panel's secure key fields put NSSecureTextField
    /// sizing and SwiftUI layout in a loop on every display cycle, which
    /// pegged the main thread (beachball) as soon as Settings opened.
    /// Every panel is checked because the window, not just the panel, spun.
    @MainActor
    func testSettingsWindowIdlesOnEveryPanel() {
        for panel in SettingsPanel.allCases {
            setenv("INFINITTY_SETTINGS_PANEL", panel.rawValue, 1)
            XCTAssertEqual(
                ProcessInfo.processInfo.environment["INFINITTY_SETTINGS_PANEL"], panel.rawValue,
                "environment is cached; select the panel another way")

            let controller = ShadcnSettingsWindowController(config: AppConfig()) { _ in }
            guard let window = controller.window else {
                XCTFail("no settings window")
                continue
            }
            window.orderFront(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))

            let cpuStart = clock()
            let wallStart = Date()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
            let cpu = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
            let wall = Date().timeIntervalSince(wallStart)
            window.close()

            let load = cpu / wall
            XCTAssertLessThan(
                load, 0.3,
                "\(panel.rawValue) panel burns \(Int(load * 100))% CPU while idle")
        }
        unsetenv("INFINITTY_SETTINGS_PANEL")
    }
}
