import Darwin
import Foundation
import Security

/// Per-instance token plus peer-executable allowlist for mutating app-control
/// verbs. Same-uid `chmod 0600` is not enough: any local process could otherwise
/// type into a pane through `/tmp/infinitty-current.sock`.
enum InfinittyControlAuth {
    static let environmentKey = "INFINITTY_CONTROL_TOKEN"
    static let unauthorized = "error: unauthorized"

    private static let lock = NSLock()
    private static var storedToken: String?

    static var token: String {
        lock.lock()
        defer { lock.unlock() }
        if let storedToken { return storedToken }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let value: String
        if status == errSecSuccess {
            value = bytes.map { String(format: "%02x", $0) }.joined()
        } else {
            value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        storedToken = value
        return value
    }

    static func replaceTokenForTesting(_ value: String) {
        lock.lock()
        storedToken = value
        lock.unlock()
    }

    static let readOnlyCommands: Set<String> = [
        "ping", "version", "instance", "list", "screen", "history",
        "last-output", "last-command", "exit-code", "subscribe", "audit",
    ]

    static let allowlistedExecutables: Set<String> = [
        "infinitty", "Infinitty", "infinitty-mcp", "infinitty-agent",
    ]

    static func commandWord(from request: String) -> String {
        let command = stripAuthPrefix(request).command
        return String(command.split(
            separator: " ", maxSplits: 1, omittingEmptySubsequences: true
        ).first ?? "")
    }

    static func isReadOnly(_ request: String) -> Bool {
        readOnlyCommands.contains(commandWord(from: request))
    }

    static func isAllowlisted(executablePath: String?) -> Bool {
        guard let executablePath, !executablePath.isEmpty else { return false }
        let name = URL(fileURLWithPath: executablePath).lastPathComponent
        return allowlistedExecutables.contains(name)
    }

    static func stripAuthPrefix(_ request: String) -> (token: String?, command: String) {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("auth ") else { return (nil, trimmed) }
        let rest = trimmed.dropFirst(5)
        guard let space = rest.firstIndex(of: " ") else {
            return (String(rest), "")
        }
        let token = String(rest[..<space])
        let command = String(rest[rest.index(after: space)...])
            .trimmingCharacters(in: .whitespaces)
        return (token, command)
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    static func authorize(
        request: String,
        executablePath: String?
    ) -> Result<String, Failure> {
        let parsed = stripAuthPrefix(request)
        let command = parsed.command
        guard !command.isEmpty else { return .failure(Failure(message: unauthorized)) }
        if isReadOnly(command) { return .success(command) }
        if isAllowlisted(executablePath: executablePath) { return .success(command) }
        if let supplied = parsed.token, supplied == token, !supplied.isEmpty {
            return .success(command)
        }
        return .failure(Failure(message: unauthorized))
    }

    static func authorize(
        request: String,
        peerProcessID: pid_t
    ) -> Result<String, Failure> {
        authorize(
            request: request,
            executablePath: AppControlServer.executablePath(for: peerProcessID))
    }
}
