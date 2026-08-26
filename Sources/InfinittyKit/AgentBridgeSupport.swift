import Foundation

/// The capabilities exposed to a provider process for one Chat lifecycle.
/// A process must never be reused across profiles because its MCP registry is
/// fixed at launch.
enum AgentExecutionProfile: String, CaseIterable, Sendable {
    case workspaceChat = "workspace-chat"
    case visibleTerminal = "visible-terminal"

    var terminalAccessEnabled: Bool { self == .visibleTerminal }
}

/// Keyed backend and tool-event identity for one chat-thread lifecycle epoch.
/// The suffix prevents a retry from clearing the tombstone or accepting late
/// tool cards that belong to cancelled work.
enum AgentConversationIdentity {
    private static let epochMarker = "#epoch="

    static func transportID(threadID: UUID, epoch: Int) -> String {
        "\(threadID.uuidString)\(epochMarker)\(epoch)"
    }

    static func transportID(threadID: UUID, agentID: String, epoch: Int) -> String {
        let safeAgent = agentID.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? "agent"
        return "\(threadID.uuidString)#agent=\(safeAgent)\(epochMarker)\(epoch)"
    }
}

/// Provider-neutral description of the bundled Infinitty stdio MCP server.
/// Each bridge serializes this into its provider's wire format, but the command
/// and security-sensitive environment stay defined in one place.
struct MCPStdioLaunchDescriptor: Equatable, Sendable {
    let name: String
    let command: String
    let arguments: [String]
    let environment: [String: String]

    /// ACP v1 requires environment variables as ordered name/value objects.
    var acpObject: [String: Any] {
        [
            "name": name,
            "command": command,
            "args": arguments,
            "env": environment.keys.sorted().map {
                ["name": $0, "value": environment[$0] ?? ""]
            },
        ]
    }

    /// Claude and Amp use the conventional MCP config object with an env map.
    var standardServerObject: [String: Any] {
        var object: [String: Any] = [
            "command": command,
            "args": arguments,
        ]
        if !environment.isEmpty { object["env"] = environment }
        return object
    }
}

/// Serializes request/response protocols that do not carry a client-generated
/// correlation id. Waiting callers are resumed in FIFO order.
actor AgentTurnGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
