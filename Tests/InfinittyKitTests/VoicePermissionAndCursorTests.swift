import AppKit
import Foundation
import XCTest
@testable import InfinittyKit

final class VoicePermissionAndCursorTests: XCTestCase {
    private let stableIdentity = VoiceAppPermissionIdentity(
        bundleIdentifier: "com.jasonkneen.infinitty",
        bundleURL: URL(fileURLWithPath: "/Applications/Infinitty.app"),
        executableURL: URL(fileURLWithPath: "/Applications/Infinitty.app/Contents/MacOS/Infinitty"),
        signingIdentifier: "com.jasonkneen.infinitty",
        teamIdentifier: "SW75ZJJ5R6")

    func testStablePermissionIdentityRequiresPackageBundleAndSignature() {
        XCTAssertTrue(stableIdentity.isStableSignedApp)
        XCTAssertFalse(VoiceAppPermissionIdentity(
            bundleIdentifier: "com.jasonkneen.infinitty",
            bundleURL: URL(fileURLWithPath: "/tmp/titerm/.build/debug"),
            executableURL: URL(fileURLWithPath: "/tmp/titerm/.build/debug/infinitty"),
            signingIdentifier: "com.jasonkneen.infinitty",
            teamIdentifier: "SW75ZJJ5R6").isStableSignedApp)
        XCTAssertFalse(VoiceAppPermissionIdentity(
            bundleIdentifier: "com.jasonkneen.infinitty",
            bundleURL: URL(fileURLWithPath: "/Applications/Infinitty.app"),
            executableURL: nil,
            signingIdentifier: nil,
            teamIdentifier: nil).isStableSignedApp)
    }

    func testPermissionStatusIsReadOnlyAndExplicitRequestRefreshesState() {
        var screenGranted = false
        var requests = 0
        var prompts: [Bool] = []
        var opened: [URL] = []
        let access = VoiceComputerPermissionAccess(
            screenGranted: { screenGranted },
            requestScreen: {
                requests += 1
                screenGranted = true
                return true
            },
            accessibilityTrusted: { prompt in prompts.append(prompt); return false },
            appIdentity: { self.stableIdentity },
            openSettingsURL: { opened.append($0); return true })

        XCTAssertFalse(access.status(.screenRecording).granted)
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(access.request(.screenRecording).granted)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(access.status(.accessibility).granted)
        XCTAssertEqual(prompts, [false])
        _ = access.request(.accessibility)
        XCTAssertEqual(prompts, [false, false, true, false])
        XCTAssertTrue(access.openSettings(.accessibility))
        XCTAssertEqual(opened, [VoicePermissionCapability.accessibility.settingsURL])
    }

    func testPermissionErrorHasStructuredRemediation() throws {
        let access = VoiceComputerPermissionAccess(
            screenGranted: { false }, requestScreen: { false },
            accessibilityTrusted: { _ in false },
            appIdentity: { self.stableIdentity })
        let payload = try XCTUnwrap(
            VoiceComputerUseError.screenRecordingPermission.structuredPermissionResult(
                using: access))
        XCTAssertEqual(payload["ok"] as? Bool, false)
        let error = try XCTUnwrap(payload["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "permission_required")
        XCTAssertEqual(error["capability"] as? String, "screen_recording")
        XCTAssertEqual(error["requires_relaunch"] as? Bool, true)
        XCTAssertTrue((error["remediation"] as? String)?
            .localizedCaseInsensitiveContains("quit and reopen") == true)
    }

    func testFloatingCursorSemanticRequestSupportsCaptionAndValidatesCoordinates() throws {
        let request = try FloatingCursorSemanticRequest(arguments: [
            "operation": "move", "x": 120, "y": 250, "note": "Build error",
        ])
        XCTAssertEqual(request.action, .move)
        XCTAssertEqual(request.point, CGPoint(x: 120, y: 250))
        XCTAssertEqual(request.caption, "Build error")
        XCTAssertThrowsError(try FloatingCursorSemanticRequest(arguments: [
            "action": "move", "x": 12,
        ]))
    }

    func testAgentCursorSemanticRequestAdaptsCanonicalFields() throws {
        let request = try AgentCursorSemanticRequest(arguments: [
            "agent_id": "agent-1", "agent_name": "Reviewer", "pane_id": "chat-2",
            "visible": true, "x": 0.25, "y": 0.75, "caption": "Look here",
            "sticky": true,
        ])
        XCTAssertEqual(request.action, .show)
        XCTAssertEqual(request.agentID, "agent-1")
        XCTAssertEqual(request.paneID, "chat-2")
        XCTAssertEqual(request.point, CGPoint(x: 0.25, y: 0.75))
        XCTAssertEqual(request.note, "Look here")
        XCTAssertTrue(request.sticky)
    }

    @MainActor
    func testPermissionHandlerReturnsJSONAndNeverPromptsForStatus() async throws {
        var prompts: [Bool] = []
        let access = VoiceComputerPermissionAccess(
            screenGranted: { true }, requestScreen: { true },
            accessibilityTrusted: { prompt in prompts.append(prompt); return true },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))
        let dispatched = try await handler.dispatchTool(
            name: "permission_status", args: ["capability": "all"])
        let raw = try XCTUnwrap(dispatched as? String)
        let data = try XCTUnwrap(raw.data(using: .utf8))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual((json["permissions"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(prompts, [false])
    }

    @MainActor
    func testComputerUsePermissionFailureReturnsStructuredToolError() async throws {
        let access = VoiceComputerPermissionAccess(
            screenGranted: { false }, requestScreen: { false },
            accessibilityTrusted: { _ in false },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))
        let dispatched = try await handler.dispatchTool(
            name: "type_text", args: ["text": "hello"])
        let raw = try XCTUnwrap(dispatched as? String)
        let data = try XCTUnwrap(raw.data(using: .utf8))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = try XCTUnwrap(json["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "permission_required")
        XCTAssertEqual(error["capability"] as? String, "accessibility")
    }
}
