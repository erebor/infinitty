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

    func testPermissionStatusIsReadOnlyAndExplicitRequestRefreshesState() async {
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
        let screenRequest = await access.request(.screenRecording)
        XCTAssertTrue(screenRequest.granted)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(access.status(.accessibility).granted)
        XCTAssertEqual(prompts, [false])
        _ = await access.request(.accessibility)
        XCTAssertEqual(prompts, [false, false, true, false])
        XCTAssertTrue(access.openSettings(.accessibility))
        XCTAssertEqual(opened, [VoicePermissionCapability.accessibility.settingsURL])
    }

    func testCameraAndMicrophoneAreFirstClassExplicitPermissionRequests() async {
        var camera = false
        var microphone = false
        var cameraRequests = 0
        var microphoneRequests = 0
        let access = VoiceComputerPermissionAccess(
            screenGranted: { true }, requestScreen: { true },
            accessibilityTrusted: { _ in true },
            cameraGranted: { camera },
            requestCamera: {
                cameraRequests += 1
                camera = true
                return true
            },
            microphoneGranted: { microphone },
            requestMicrophone: {
                microphoneRequests += 1
                microphone = true
                return true
            },
            appIdentity: { self.stableIdentity })

        XCTAssertFalse(access.status(.camera).granted)
        XCTAssertFalse(access.status(.microphone).granted)
        let cameraRequest = await access.request(.camera)
        let microphoneRequest = await access.request(.microphone)
        XCTAssertTrue(cameraRequest.granted)
        XCTAssertTrue(microphoneRequest.granted)
        XCTAssertEqual(cameraRequests, 1)
        XCTAssertEqual(microphoneRequests, 1)
        XCTAssertEqual(
            VoicePermissionCapability.camera.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }

    func testCameraRequestWaitsForAuthorizationCompletion() async {
        var camera = false
        let access = VoiceComputerPermissionAccess(
            screenGranted: { true }, requestScreen: { true },
            accessibilityTrusted: { _ in true },
            cameraGranted: { camera },
            requestCamera: {
                try? await Task.sleep(nanoseconds: 20_000_000)
                camera = true
                return true
            },
            appIdentity: { self.stableIdentity })

        let result = await access.request(.camera)
        XCTAssertTrue(result.granted)
        XCTAssertTrue(camera)
    }

    func testDevPermissionProbeArgumentsAreExplicitAndDeduplicated() {
        XCTAssertEqual(
            VoiceComputerPermissionAccess.requestedCapabilities(arguments: [
                "infinitty", "--infinitty-request-permissions",
                "screen_recording,camera,camera,microphone",
            ]),
            [.screenRecording, .camera, .microphone])
        XCTAssertEqual(
            VoiceComputerPermissionAccess.requestedCapabilities(arguments: [
                "infinitty", "--infinitty-request-permissions", "all",
            ]),
            VoicePermissionCapability.allCases)
        XCTAssertTrue(
            VoiceComputerPermissionAccess.requestedCapabilities(arguments: ["infinitty"])
                .isEmpty)
    }

    func testPermissionRequestPlanAwaitsMediaThenOpensOneSettingsFlow() {
        XCTAssertEqual(
            VoiceComputerPermissionAccess.serializedRequestPlan(
                VoicePermissionCapability.allCases,
                isGranted: { _ in false }),
            [.camera, .microphone, .screenRecording])
        XCTAssertEqual(
            VoiceComputerPermissionAccess.serializedRequestPlan(
                VoicePermissionCapability.allCases,
                isGranted: { [.camera, .microphone, .screenRecording].contains($0) }),
            [.accessibility])
        XCTAssertEqual(
            VoiceComputerPermissionAccess.serializedRequestPlan(
                VoicePermissionCapability.allCases,
                isGranted: { $0 != .fullDiskAccess }),
            [.fullDiskAccess])
    }

    @MainActor
    func testAllPermissionToolUsesSerializedPlanAndReturnsEveryStatus() async throws {
        var order: [VoicePermissionCapability] = []
        var camera = false
        var microphone = false
        let access = VoiceComputerPermissionAccess(
            screenGranted: { false },
            requestScreen: { order.append(.screenRecording); return false },
            accessibilityTrusted: { _ in false },
            cameraGranted: { camera },
            requestCamera: {
                order.append(.camera)
                camera = true
                return true
            },
            microphoneGranted: { microphone },
            requestMicrophone: {
                order.append(.microphone)
                microphone = true
                return true
            },
            fullDiskAccessGranted: { false },
            requestFullDiskAccess: { order.append(.fullDiskAccess); return false },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))

        let raw = try await handler.permission_request(["capability": "all"])
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(order, [.camera, .microphone, .screenRecording])
        XCTAssertEqual(json["ok"] as? Bool, false)
        XCTAssertEqual(
            (json["permissions"] as? [[String: Any]])?.count,
            VoicePermissionCapability.allCases.count)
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

    @MainActor
    func testCaptionCursorLabelsBlueCursorWithoutScreenOrAccessibilityPermission() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        FloatingCursorIntegration.installIn(window)
        let cursor = FloatingCursorManager.shared.userCursor
        defer {
            cursor.showLabel = false
            cursor.label = "Cursor"
            FloatingCursorIntegration.uninstall()
        }
        let access = VoiceComputerPermissionAccess(
            screenGranted: { false }, requestScreen: { false },
            accessibilityTrusted: { _ in false },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))

        let raw = try await handler.caption_cursor(["caption": "Build failed here"])
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual(cursor.label, "Build failed here")
        XCTAssertTrue(cursor.showLabel)
    }

    @MainActor
    func testCaptionCursorRejectsOneSidedCoordinates() async throws {
        let handler = FloatingCursorToolHandler()
        let result = try await handler.caption_cursor([
            "caption": "Move here", "x": 120,
        ])
        XCTAssertEqual(result, "Error: Cursor coordinates require both x and y")
    }

    @MainActor
    func testCoordinateAnnotationDoesNotRequireScreenOrAccessibilityPermission() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        FloatingCursorIntegration.installIn(window)
        let cursor = FloatingCursorManager.shared.userCursor
        defer {
            cursor.clearAnnotations()
            FloatingCursorIntegration.uninstall()
        }
        let access = VoiceComputerPermissionAccess(
            screenGranted: { false }, requestScreen: { false },
            accessibilityTrusted: { _ in false },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))
        let frame = try XCTUnwrap(NSScreen.main?.visibleFrame)

        let result = try await handler.annotate_screen([
            "shape": "rectangle", "x": frame.midX, "y": frame.midY,
            "width": 80, "height": 50, "caption": "This area",
        ])
        XCTAssertTrue(result.contains("Drew"))
        XCTAssertEqual(cursor.activeAnnotations.count, 1)
    }

    @MainActor
    func testRectangleAnnotationRejectsCoordinatesOutsideDisplays() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        FloatingCursorIntegration.installIn(window)
        defer { FloatingCursorIntegration.uninstall() }
        let handler = FloatingCursorToolHandler()

        do {
            _ = try await handler.annotate_screen([
                "shape": "rectangle",
                "x": CGFloat.greatestFiniteMagnitude,
                "y": CGFloat.greatestFiniteMagnitude,
                "width": 80, "height": 50,
            ])
            XCTFail("Off-display annotations must fail")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "Annotation coordinates are outside every display")
        }
    }

    @MainActor
    func testClipboardToolWritesReadsAndClearsDirectly() async throws {
        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let previous { pasteboard.setString(previous, forType: .string) }
        }
        let handler = FloatingCursorToolHandler()
        let value = "Infinitty clipboard \(UUID().uuidString)"

        let writeRaw = try await handler.clipboard_action([
            "operation": "write", "text": value,
        ])
        let write = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(writeRaw.utf8)) as? [String: Any])
        XCTAssertEqual(write["ok"] as? Bool, true)
        XCTAssertEqual(write["characters"] as? Int, value.count)

        let readRaw = try await handler.clipboard_action(["operation": "read"])
        let read = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(readRaw.utf8)) as? [String: Any])
        XCTAssertEqual(read["text"] as? String, value)

        _ = try await handler.clipboard_action(["operation": "clear"])
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    @MainActor
    func testMenuToolReturnsAccessibilityRemediationInsteadOfClaimingItCannotFindMenu() async throws {
        let access = VoiceComputerPermissionAccess(
            screenGranted: { true }, requestScreen: { true },
            accessibilityTrusted: { _ in false },
            appIdentity: { self.stableIdentity })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))

        let dispatched = try await handler.dispatchTool(
            name: "menu_action", args: ["target": "Apple menu"])
        let raw = try XCTUnwrap(dispatched as? String)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        let error = try XCTUnwrap(json["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "permission_required")
        XCTAssertEqual(error["capability"] as? String, "accessibility")
    }

    @MainActor
    func testFloatingCursorSemanticMoveRejectsCoordinatesOutsideDisplays() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        FloatingCursorIntegration.installIn(window)
        defer { FloatingCursorIntegration.uninstall() }

        let request = try FloatingCursorSemanticRequest(arguments: [
            "action": "move", "x": CGFloat.greatestFiniteMagnitude,
            "y": CGFloat.greatestFiniteMagnitude,
        ])
        let result = FloatingCursorIntegration.perform(request)

        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(
            result["error"] as? String,
            "Cursor coordinate is outside every display")
    }

    func testCloudVisionDefaultsToActiveWindowAndRequiresExplicitDisplayConsent() {
        XCTAssertEqual(
            VoiceScreenCapturePolicy.cloudAnalysisScope(
                explicitDisplayConsent: false),
            .activeWindow)
        XCTAssertEqual(
            VoiceScreenCapturePolicy.cloudAnalysisScope(
                explicitDisplayConsent: true),
            .currentDisplay)
    }

    func testScreenQuestionsDistinguishCurrentDisplayFromAllDisplaysAndWindow() {
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: nil, question: "Show me my whole screen"), .currentDisplay)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: nil, question: "Point to the Apple menu"), .currentDisplay)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: nil, question: "Where is the macOS Dock?"), .currentDisplay)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: nil, question: "Look at the browser on my other screen behind Infinitty"),
            .allDisplays)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: "active_window", question: "Where is the Apple menu?"), .activeWindow)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: "all_displays", question: "Show my screen"), .allDisplays)
        XCTAssertEqual(VoiceScreenQueryPolicy.captureScope(
            scope: nil, question: "Show the left screen"), .allDisplays)
    }

    func testDisplaySelectionUsesCursorDisplayUnlessAllDisplaysWereExplicit() {
        let displays = [
            VoiceScreenDisplayDescriptor(
                displayID: 11, appKitFrame: CGRect(x: 0, y: 0, width: 1000, height: 800)),
            VoiceScreenDisplayDescriptor(
                displayID: 22, appKitFrame: CGRect(x: 1000, y: 0, width: 1400, height: 900)),
        ]
        let cursor = CGPoint(x: 1600, y: 450)

        XCTAssertEqual(
            VoiceScreenDisplaySelector.select(
                displays, cursor: cursor, scope: .currentDisplay).map(\.displayID),
            [22])
        XCTAssertEqual(
            VoiceScreenDisplaySelector.select(
                displays, cursor: cursor, scope: .allDisplays).map(\.displayID),
            [22, 11])
    }

    func testCenteredScreenSquareUsesExactDisplayFrame() {
        let display = CGRect(x: 1000, y: 200, width: 1600, height: 900)
        let square = VoiceScreenGeometry.centeredSquare(in: display)

        XCTAssertEqual(square.width, square.height)
        XCTAssertEqual(square.midX, display.midX, accuracy: 0.001)
        XCTAssertEqual(square.midY, display.midY, accuracy: 0.001)
        XCTAssertTrue(display.contains(square))
    }

    func testSystemChromeTargetsHaveDeterministicDisplayCoordinates() throws {
        let display = CGRect(x: 100, y: 200, width: 1600, height: 900)
        let apple = try XCTUnwrap(VoiceSystemScreenTargetResolver.target(
            for: "Apple menu", displayBounds: display, menuBarHeight: 28))
        XCTAssertEqual(apple.label, "Apple menu")
        XCTAssertEqual(apple.quartzRect, CGRect(x: 102, y: 201, width: 38, height: 28))

        let dock = try XCTUnwrap(VoiceSystemScreenTargetResolver.target(
            for: "macOS Dock", displayBounds: display,
            dockOrientation: "right"))
        XCTAssertEqual(dock.label, "macOS Dock")
        XCTAssertEqual(dock.quartzRect.maxX, display.maxX)
        XCTAssertGreaterThan(dock.quartzRect.height, display.height * 0.9)
    }

    func testLatestScreenCaptureIsPersistedForPreviewAndLaterTurns() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceScreenArtifactStore(directoryURL: directory)
        let capture = VoiceScreenCapture(
            imageData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            window: VoiceComputerUseWindowInfo(
                id: 1, pid: 2, owner: "Infinitty", name: "Screen",
                quartzBounds: CGRect(x: 0, y: 0, width: 100, height: 100)),
            pixelSize: CGSize(width: 100, height: 100))

        let url = try store.save(capture)

        XCTAssertEqual(url.lastPathComponent, "Latest Screen.jpg")
        XCTAssertEqual(try Data(contentsOf: url), capture.imageData)
        XCTAssertEqual(
            VoiceScreenArtifactStore(directoryURL: directory).latestURL,
            url)
    }

    @MainActor
    func testTwoDisplayCaptureKeepsLatestScreenshotPixelIdenticalToCursorDisplay() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceScreenArtifactStore(directoryURL: directory)
        let captures = [
            VoiceScreenCapture(
                imageData: try testJPEG(color: .red),
                window: VoiceComputerUseWindowInfo(
                    id: 1, pid: 2, owner: "Screen 1 of 2", name: "left",
                    quartzBounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080)),
                pixelSize: CGSize(width: 20, height: 10)),
            VoiceScreenCapture(
                imageData: try testJPEG(color: .blue),
                window: VoiceComputerUseWindowInfo(
                    id: 2, pid: 2, owner: "Screen 2 of 2", name: "right",
                    quartzBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)),
                pixelSize: CGSize(width: 20, height: 10)),
        ]

        let combinedURL = try store.save(captures)

        XCTAssertEqual(try Data(contentsOf: combinedURL), captures[0].imageData)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Latest Screen 1.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Latest Screen 2.jpg").path))
        let manifestData = try Data(contentsOf: directory.appendingPathComponent(
            "Latest Screen.json"))
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let displays = try XCTUnwrap(manifest["displays"] as? [[String: Any]])
        XCTAssertEqual(displays.count, 2)
        XCTAssertEqual(displays[0]["file"] as? String, "Latest Screen 1.jpg")
        XCTAssertEqual(displays[1]["file"] as? String, "Latest Screen 2.jpg")

        _ = try store.save(captures[0])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Latest Screen 1.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Latest Screen 2.jpg").path))
    }

    func testScreenPixelCoordinatesMapThroughTheSelectedDisplayFrame() {
        let capture = VoiceScreenCapture(
            imageData: Data(),
            window: VoiceComputerUseWindowInfo(
                id: 2, pid: 2, owner: "Screen 2", name: "left",
                quartzBounds: CGRect(x: -1920, y: 120, width: 1920, height: 1080)),
            pixelSize: CGSize(width: 960, height: 540))

        let target = capture.quartzTarget(
            pixelRect: CGRect(x: 480, y: 270, width: 96, height: 54),
            label: "Code")

        XCTAssertEqual(target.quartzRect.origin.x, -960, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.origin.y, 660, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.width, 192, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.height, 108, accuracy: 0.001)
    }

    @MainActor
    private func testJPEG(color: NSColor) throws -> Data {
        let image = NSImage(size: NSSize(width: 20, height: 10))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 20, height: 10).fill()
        image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        return try XCTUnwrap(bitmap.representation(
            using: .jpeg, properties: [.compressionFactor: 0.9]))
    }

    func testActiveWindowCapturePrefersExactWindowAndFallsBackOnlyToSameProcess() {
        let target = VoiceComputerUseWindowInfo(
            id: 42, pid: 9001, owner: "Target", name: "Document",
            quartzBounds: CGRect(x: 10, y: 20, width: 800, height: 600))
        let candidates = [
            VoiceScreenCaptureWindowCandidate(
                id: 7, pid: 123, frame: CGRect(x: 0, y: 0, width: 1200, height: 900)),
            VoiceScreenCaptureWindowCandidate(
                id: 42, pid: 9001, frame: CGRect(x: 10, y: 20, width: 800, height: 600)),
        ]

        XCTAssertEqual(
            VoiceScreenCaptureWindowSelector.index(for: target, candidates: candidates), 1)
        XCTAssertEqual(
            VoiceScreenCaptureWindowSelector.index(
                for: target,
                candidates: [
                    .init(id: 8, pid: 9001, frame: CGRect(x: 10, y: 20, width: 800, height: 600)),
                ]),
            0)
        XCTAssertNil(
            VoiceScreenCaptureWindowSelector.index(
                for: target,
                candidates: [
                    .init(id: 9, pid: 123, frame: CGRect(x: 0, y: 0, width: 1200, height: 900)),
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
        XCTAssertEqual(
            (json["permissions"] as? [[String: Any]])?.count,
            VoicePermissionCapability.allCases.count)
        XCTAssertEqual(prompts, [false])
    }

    @MainActor
    func testCanonicalPermissionOpenAcceptsPermissionAndRequestRequiresOne() async throws {
        var opened: [URL] = []
        let access = VoiceComputerPermissionAccess(
            screenGranted: { true }, requestScreen: { true },
            accessibilityTrusted: { _ in true },
            appIdentity: { self.stableIdentity },
            openSettingsURL: { opened.append($0); return true })
        let handler = FloatingCursorToolHandler(
            computerUse: VoiceComputerUseController(permissionAccess: access))

        _ = try await handler.performSemanticPermissionOperation(
            "system.permission_open",
            arguments: ["permission": "accessibility"])
        XCTAssertEqual(opened, [VoicePermissionCapability.accessibility.settingsURL])
        do {
            _ = try await handler.performSemanticPermissionOperation(
                "system.permission_request", arguments: [:])
            XCTFail("A mutating permission request must name its capability")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("requires a capability"))
        }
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
