import AppKit
import XCTest
@testable import InfinittyKit

@MainActor
final class AgentCursorWindowScopeTests: XCTestCase {
    func testCursorRendersOnlyInItsOwnerWindow() {
        let manager = AgentCursorManager()
        let first = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        manager.registerCursor(for: "agent-1", name: "Agent")

        manager.showCursor(
            for: "agent-1", in: first, at: CGPoint(x: 40, y: 50), sticky: true)

        XCTAssertEqual(manager.cursors(in: first).map(\.id), ["agent-1"])
        XCTAssertTrue(manager.cursors(in: second).isEmpty)
    }

    func testMovingCursorTransfersOwnershipWithoutDuplication() {
        let manager = AgentCursorManager()
        let first = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        manager.registerCursor(for: "agent-1", name: "Agent")
        manager.showCursor(
            for: "agent-1", in: first, at: CGPoint(x: 40, y: 50), sticky: true)

        manager.showCursor(
            for: "agent-1", in: second, at: CGPoint(x: 60, y: 70), sticky: true)

        XCTAssertTrue(manager.cursors(in: first).isEmpty)
        XCTAssertEqual(manager.cursors(in: second).map(\.id), ["agent-1"])
        XCTAssertEqual(manager.cursors.count, 1)
    }

    func testEachOverlayRetainsItsWindowIdentity() throws {
        let manager = AgentCursorManager()
        let first = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)

        let firstOverlay = try XCTUnwrap(
            AgentCursorOverlayView.install(in: first, manager: manager))
        let secondOverlay = try XCTUnwrap(
            AgentCursorOverlayView.install(in: second, manager: manager))

        XCTAssertEqual(firstOverlay.ownerWindowID, ObjectIdentifier(first))
        XCTAssertEqual(secondOverlay.ownerWindowID, ObjectIdentifier(second))
        XCTAssertNotEqual(firstOverlay.ownerWindowID, secondOverlay.ownerWindowID)
    }
}
