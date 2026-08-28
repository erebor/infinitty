import AppKit

/// One sticky confirmation per voice session before HID click/type/key/scroll
/// or `execute_command`. Accessibility grant is not consent to drive the Mac.
enum VoiceHIDSessionConsent {
    private static var sessionAllowed = false

    static func reset() {
        sessionAllowed = false
    }

    @MainActor
    static func confirm(_ action: String) -> Bool {
        if sessionAllowed { return true }
        let alert = NSAlert()
        alert.messageText = "Allow Infinitty Voice to control this Mac?"
        alert.informativeText =
            "The voice assistant wants to \(action). This can click, type, and run commands in other apps."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Allow this session")
        alert.addButton(withTitle: "Deny")
        let allowed = alert.runModal() == .alertFirstButtonReturn
        if allowed { sessionAllowed = true }
        return allowed
    }
}
