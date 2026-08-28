import Darwin
import Foundation
import InfinittyCommandCore

public enum ExternalMCPComponentState: String, Equatable, Sendable {
    case notInstalled
    case installed
    case stale
    case conflict
    case invalidConfiguration
    case unavailable
}

public struct ExternalMCPInstallationStatus: Equatable, Sendable {
    public let codex: ExternalMCPComponentState
    public let claude: ExternalMCPComponentState
    public let claudeHooks: ExternalMCPComponentState

    public var summary: String {
        let installed = [codex, claude].filter { $0 == .installed }.count
        let conflicts = [codex, claude, claudeHooks].filter {
            $0 == .conflict || $0 == .invalidConfiguration
        }.count
        if conflicts > 0 {
            return "External CLI integration needs attention in \(conflicts) configuration"
                + (conflicts == 1 ? "." : "s.")
        }
        if installed == 2 && claudeHooks == .installed {
            return "Installed for Codex and Claude, including Claude Channel hooks."
        }
        if installed > 0 {
            return "Installed for \(installed) detected external CLI"
                + (installed == 1 ? "." : "s.")
        }
        return "Not installed. Embedded Chat agents configure tools automatically."
    }
}

public struct ExternalMCPReconciliationResult: Equatable, Sendable {
    public let status: ExternalMCPInstallationStatus
    public let errors: [String]

    public var succeeded: Bool { errors.isEmpty }
}

/// Writes the bundled `infinitty-mcp` server into Codex's and Claude's MCP
/// config files, and (when enabled) installs the provider-neutral Claude
/// context hooks so the CLIs gain terminal/Channel awareness automatically.
///
/// This is what makes "the latter two have access to a full suite of tools
/// to control the terminal interface" — when Codex or Claude is picked,
/// infinitty registers itself as an MCP server and the CLIs discover the
/// full tool suite exposed by `infinitty-mcp` (list_panes, run, key, screen,
/// history, send, last_output, app configuration, etc.) without per-call wiring.
///
/// Idempotent: re-running replaces the entry, not the file. Matched on
/// `[mcp_servers.infinitty]` (TOML) and on `mcpServers.infinitty` (JSON).
public enum MCPConfiguration {
    static let serverName = "infinitty"
    static let ownershipEnvironmentKey = "INFINITTY_MCP_MANAGED_BY"
    static let ownershipIdentifier = "com.jasonkneen.infinitty"
    private static let codexOwnershipComment =
        "# Managed by Infinitty (com.jasonkneen.infinitty)"
    private static let claudeHookOwnershipPrefix =
        "\(ownershipEnvironmentKey)=\(shellQuoted(ownershipIdentifier)) "
    private static let mutationLock = NSLock()
    static let claudePermissionPromptToolName =
        "mcp__infinitty__infinitty_permission_prompt"
    static let claudeAppControlToolNames = InfinittyCommandDomain.allCases.map {
        "mcp__\(serverName)__infinitty_\($0.rawValue)"
    }

    private static let channelHookEvents = ["SessionStart", "UserPromptSubmit"]

    /// Absolute path to the provider-neutral agent edge that ships next to
    /// the MCP executable. Hooks use this binary to read the pane-bound
    /// Channel without loading the GUI or a provider SDK.
    public static func agentExecutablePath(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        let candidates: [String] = [
            bundle.executableURL?.deletingLastPathComponent()
                .appendingPathComponent("infinitty-agent").path,
            "\(bundle.bundlePath)/Contents/MacOS/infinitty-agent",
            "\(bundle.bundlePath)/MacOS/infinitty-agent",
        ].compactMap { $0 }
        return candidates.first {
            fileManager.isExecutableFile(atPath: $0)
        }
    }

    /// Path to the bundled Claude-compatible hook script for a hook phase.
    public static func claudeChannelHookPath(
        event: String = "UserPromptSubmit",
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        let fileName = event == "SessionStart"
            ? "infinitty-agent-context-session-start.sh"
            : "infinitty-agent-context-user-prompt-submit.sh"
        let candidates: [String] = [
            bundle.resourceURL?.appendingPathComponent(
                "shell-integration/\(fileName)").path,
            "\(bundle.bundlePath)/Contents/Resources/shell-integration/"
                + fileName,
        ].compactMap { $0 }
        return candidates.first {
            fileManager.isExecutableFile(atPath: $0)
        }
    }

    /// Absolute path to the infinitty-mcp binary that ships inside the
    /// app bundle (sibling of the main executable). Re-checked lazily so
    /// tests can swap Bundle.main; in production this resolves to
    /// <infinitty.app>/Contents/MacOS/infinitty-mcp.
    public static func mcpExecutablePath(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        let candidates: [String] = [
            bundle.executableURL?.deletingLastPathComponent()
                .appendingPathComponent("infinitty-mcp").path,
            "\(bundle.bundlePath)/Contents/MacOS/infinitty-mcp",
            "\(bundle.bundlePath)/MacOS/infinitty-mcp",
        ].compactMap { $0 }

        return candidates.first {
            fileManager.isExecutableFile(atPath: $0)
        }
    }

    static func embeddedServerDescriptor(
        binaryPath: String,
        appSocketPath: String,
        profile: AgentExecutionProfile,
        assistantScopeID: String? = nil
    ) -> MCPStdioLaunchDescriptor {
        var environment = [
            "INFINITTY_APP_SOCKET": appSocketPath,
            "INFINITTY_MCP_PROFILE": profile.rawValue,
            InfinittyControlAuth.environmentKey: InfinittyControlAuth.token,
        ]
        if let assistantScopeID,
           !assistantScopeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            environment["INFINITTY_ASSISTANT_SCOPE"] = assistantScopeID
        }
        return MCPStdioLaunchDescriptor(
            name: serverName,
            command: binaryPath,
            arguments: [],
            environment: environment)
    }

    static func acpMCPServers(
        binaryPath: String,
        appSocketPath: String,
        profile: AgentExecutionProfile,
        assistantScopeID: String? = nil
    ) -> [[String: Any]] {
        [embeddedServerDescriptor(
            binaryPath: binaryPath,
            appSocketPath: appSocketPath,
            profile: profile,
            assistantScopeID: assistantScopeID).acpObject]
    }

    static func ampMCPJSON(
        binaryPath: String,
        appSocketPath: String,
        profile: AgentExecutionProfile,
        assistantScopeID: String? = nil
    ) -> String? {
        let descriptor = embeddedServerDescriptor(
            binaryPath: binaryPath,
            appSocketPath: appSocketPath,
            profile: profile,
            assistantScopeID: assistantScopeID)
        // Amp's `--mcp-config` accepts the server-name map itself. The
        // persistent settings-file key is `amp.mcpServers`, but wrapping an
        // ephemeral flag value in that key is rejected by the CLI parser.
        let root: [String: Any] = [
            serverName: descriptor.standardServerObject,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Codex

    /// Path to Codex's config.toml, honoring $CODEX_HOME.
    public static func codexConfigURL(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let home = environment["CODEX_HOME"]
            ?? NSString(string: "~/.codex").expandingTildeInPath
        return URL(fileURLWithPath: home).appendingPathComponent("config.toml")
    }

    /// `[mcp_servers.infinitty]` block to merge into Codex's config.
    /// Returns nil when the MCP binary isn't reachable from this app
    /// bundle (e.g. a stripped Release cut, or running from CLI without
    /// a built `.app`).
    public static func codexTOMLBlock(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        guard let binary = mcpExecutablePath(fileManager: fileManager, bundle: bundle) else { return nil }
        return codexTOMLBlock(binaryPath: binary)
    }

    /// Lower-level helper: merge the `[mcp_servers.infinitty]` block into
    /// an existing Codex config string, given an explicit binary path.
    /// Exposed so unit tests can verify merge semantics without needing
    /// the bundled MCP exec to live inside Bundle.main.
    public static func mergedCodexConfigTOML(
        existing: String, binaryPath: String
    ) -> String {
        let block = codexTOMLBlock(binaryPath: binaryPath)
        let header = "[mcp_servers.\(serverName)]"
        var lines = existing.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == header
        }) {
            var blockStart = start
            if start > 0,
               lines[start - 1].trimmingCharacters(in: .whitespaces)
                == codexOwnershipComment {
                blockStart -= 1
            }
            var end = start + 1
            while end < lines.count {
                let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                    if trimmed == "[mcp_servers.\(serverName).env]" {
                        end += 1
                        continue
                    }
                    break
                }
                end += 1
            }
            let current = lines[blockStart..<end].joined(separator: "\n")
            guard codexBlockIsOwned(current, binaryPath: binaryPath) else {
                return existing
            }
            lines.replaceSubrange(blockStart..<end, with: block
                .trimmingCharacters(in: .newlines)
                .components(separatedBy: "\n"))
            var result = lines.joined(separator: "\n")
            if existing.hasSuffix("\n"), !result.hasSuffix("\n") { result += "\n" }
            return result
        }
        let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        return existing + separator + block
    }

    static func codexTOMLBlock(binaryPath: String) -> String {
        let quoted = tomlQuoted(binaryPath)
        return """
        \(codexOwnershipComment)
        [mcp_servers.\(serverName)]
        command = \(quoted)
        [mcp_servers.\(serverName).env]
        \(ownershipEnvironmentKey) = \(tomlQuoted(ownershipIdentifier))

        """
    }

    static func removingOwnedCodexConfigTOML(
        existing: String,
        binaryPath: String
    ) -> (contents: String, removed: Bool) {
        let header = "[mcp_servers.\(serverName)]"
        var lines = existing.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == header
        }) else { return (existing, false) }
        var blockStart = start
        if start > 0,
           lines[start - 1].trimmingCharacters(in: .whitespaces)
            == codexOwnershipComment {
            blockStart -= 1
        }
        var end = start + 1
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                if trimmed == "[mcp_servers.\(serverName).env]" {
                    end += 1
                    continue
                }
                break
            }
            end += 1
        }
        let block = lines[blockStart..<end].joined(separator: "\n")
        guard codexBlockIsOwned(block, binaryPath: binaryPath) else {
            return (existing, false)
        }
        lines.removeSubrange(blockStart..<end)
        while blockStart < lines.count,
              lines[blockStart].isEmpty,
              blockStart > 0,
              lines[blockStart - 1].isEmpty {
            lines.remove(at: blockStart)
        }
        return (lines.joined(separator: "\n"), true)
    }

    private static func codexBlockIsOwned(
        _ block: String,
        binaryPath: String
    ) -> Bool {
        if block.contains(codexOwnershipComment)
            || block.contains("\(ownershipEnvironmentKey) = \(tomlQuoted(ownershipIdentifier))") {
            return true
        }
        return codexCommandPath(in: block).map {
            canonicalPath($0) == canonicalPath(binaryPath)
                || isKnownLegacyInstalledMCPPath($0)
        } ?? false
    }

    /// Before ownership markers were introduced, Infinitty installed this one
    /// exact application-bundle command. It is safe to adopt and migrate; an
    /// arbitrary similarly named command elsewhere remains a conflict.
    private static func isKnownLegacyInstalledMCPPath(_ path: String) -> Bool {
        canonicalPath(path)
            == "/Applications/Infinitty.app/Contents/MacOS/infinitty-mcp"
    }

    private static func codexCommandPath(in block: String) -> String? {
        for line in block.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("command"),
                  let separator = trimmed.firstIndex(of: "=") else { continue }
            let encoded = trimmed[trimmed.index(after: separator)...]
                .trimmingCharacters(in: .whitespaces)
            guard let data = encoded.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(
                    with: data, options: [.fragmentsAllowed]) as? String else {
                return nil
            }
            return value
        }
        return nil
    }

    static func codexConfigOverride(binaryPath: String) -> String {
        "mcp_servers.\(serverName).command=\(tomlQuoted(binaryPath))"
    }

    /// Codex `-c` override values for the ephemeral bridge launch. When an app
    /// control-socket path is supplied it is injected as the MCP server's
    /// `INFINITTY_APP_SOCKET` env var, so the spawned `infinitty-mcp` targets
    /// THIS running instance rather than falling back to the shared
    /// `/tmp/infinitty-current.sock` symlink (which can be stale/dangling).
    static func codexConfigOverrides(
        binaryPath: String,
        appSocketPath: String? = nil,
        profile: AgentExecutionProfile? = nil
    ) -> [String] {
        var overrides = [codexConfigOverride(binaryPath: binaryPath)]
        if let appSocketPath {
            overrides.append(
                "mcp_servers.\(serverName).env.INFINITTY_APP_SOCKET=\(tomlQuoted(appSocketPath))")
        }
        if let profile {
            overrides.append(
                "mcp_servers.\(serverName).env.INFINITTY_MCP_PROFILE=\(tomlQuoted(profile.rawValue))")
        }
        return overrides
    }

    /// Append `[mcp_servers.infinitty]` to Codex's user-level config.toml
    /// unless it's already present. Idempotent.
    @discardableResult
    public static func registerWithCodex(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let binary = mcpExecutablePath(fileManager: fileManager, bundle: bundle) else { return false }
        let url = codexConfigURL(fileManager: fileManager, environment: environment)
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return false
        }
        return withConfigurationLock(url: url) {
            let existing: String
            if fileManager.fileExists(atPath: url.path) {
                guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
                    return false
                }
                existing = contents
            } else {
                existing = ""
            }
            let merged = mergedCodexConfigTOML(
                existing: existing, binaryPath: binary)
            guard merged != existing
                    || codexBlockIsOwned(existing, binaryPath: binary) else {
                return false
            }
            do {
                if merged != existing {
                    try merged.write(to: url, atomically: true, encoding: .utf8)
                    _ = chmod(url.path, 0o600)
                }
                return true
            } catch {
                return false
            }
        }
    }

    // MARK: - Claude

    /// Path to Claude Code's user-scoped MCP configuration. Project-scoped
    /// servers live in `<project>/.mcp.json`; user-scoped servers are stored
    /// in `~/.claude.json` and are available from every working directory.
    public static func claudeMCPConfigURL(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let home = environment["HOME"] ?? fileManager.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
    }

    /// JSON content for `~/.claude.json` (top-level
    /// `mcpServers` object). Kept minimal — Claude CLI picks up the
    /// `command` field and runs it as stdio MCP.
    public static func claudeMCPJSON(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> Data? {
        guard let binary = mcpExecutablePath(fileManager: fileManager, bundle: bundle) else { return nil }
        return claudeMCPJSON(binaryPath: binary)
    }

    static func claudeMCPJSON(
        binaryPath: String,
        appSocketPath: String? = nil,
        profile: AgentExecutionProfile? = nil,
        assistantScopeID: String? = nil
    ) -> Data? {
        let server: [String: Any]
        if let appSocketPath, let profile {
            var embedded = embeddedServerDescriptor(
                binaryPath: binaryPath,
                appSocketPath: appSocketPath,
                profile: profile,
                assistantScopeID: assistantScopeID).standardServerObject
            embedded["alwaysLoad"] = true
            server = embedded
        } else {
            server = ["command": binaryPath, "alwaysLoad": true]
        }
        let obj: [String: Any] = ["mcpServers": [serverName: server]]
        return try? JSONSerialization.data(
            withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }

    /// Write the infinitty MCP entry into Claude's user config. If a
    /// pre-existing file lists other MCP servers, the infinitty entry is
    /// merged alongside them. Always returns the new file contents'
    /// server list (for logging / status reporting).
    @discardableResult
    public static func registerWithClaude(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let binary = mcpExecutablePath(fileManager: fileManager, bundle: bundle) else { return false }
        let url = claudeMCPConfigURL(fileManager: fileManager, environment: environment)
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return false
        }

        return withConfigurationLock(url: url) {
            let existing: Data?
            if fileManager.fileExists(atPath: url.path) {
                guard let contents = try? Data(contentsOf: url) else { return false }
                existing = contents
            } else {
                existing = nil
            }
            guard let data = mergedClaudeMCPJSON(
                existing: existing, binaryPath: binary) else { return false }
            do {
                if data != existing {
                    try data.write(to: url, options: .atomic)
                    _ = chmod(url.path, 0o600)
                }
                return true
            } catch {
                return false
            }
        }
    }

    /// Path to Claude Code's user settings, separate from its MCP registry.
    /// Hook installation merges this file and preserves every existing
    /// provider hook.
    public static func claudeSettingsURL(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let home = environment["HOME"] ?? fileManager.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent(".claude/settings.json")
    }

    /// Idempotently add the Channel context hook to Claude's SessionStart and
    /// UserPromptSubmit phases. Existing hooks and matchers remain untouched.
    static func mergedClaudeChannelHookSettings(
        existing: Data?, commandPath: String
    ) -> Data? {
        mergedClaudeChannelHookSettings(
            existing: existing,
            commandPaths: Dictionary(
                uniqueKeysWithValues: channelHookEvents.map { ($0, commandPath) }))
    }

    static func mergedClaudeChannelHookSettings(
        existing: Data?, commandPaths: [String: String]
    ) -> Data? {
        var root: [String: Any] = [:]
        if let existing {
            guard let parsed = try? JSONSerialization.jsonObject(with: existing)
                as? [String: Any]
            else { return nil }
            root = parsed
        }

        var hooks: [String: Any]
        if let existingHooks = root["hooks"] {
            guard let parsedHooks = existingHooks as? [String: Any] else {
                return nil
            }
            hooks = parsedHooks
        } else {
            hooks = [:]
        }

        for event in channelHookEvents {
            guard let commandPath = commandPaths[event] else { return nil }
            let hook: [String: Any] = [
                "hooks": [[
                    "type": "command",
                    "command": managedClaudeHookCommand(commandPath),
                ] as [String: Any]],
            ]
            var entries: [Any]
            if let existingEntries = hooks[event] {
                guard let parsedEntries = existingEntries as? [Any] else {
                    return nil
                }
                entries = parsedEntries.compactMap { rawEntry in
                    guard let entry = rawEntry as? [String: Any],
                          let nested = entry["hooks"] as? [Any] else {
                        return rawEntry
                    }
                    let retained = nested.filter { rawHook in
                        guard let command = (rawHook as? [String: Any])?["command"]
                                as? String else { return true }
                        return !isOwnedClaudeHookCommand(command)
                            && !isLegacyClaudeHookCommand(
                                command, expectedPath: commandPath)
                    }
                    guard !retained.isEmpty else { return nil }
                    var updated = entry
                    updated["hooks"] = retained
                    return updated
                }
            } else {
                entries = []
            }
            entries.append(hook)
            hooks[event] = entries
        }
        root["hooks"] = hooks
        let result = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys])
        return result
    }

    /// Write the provider-neutral Channel hooks into Claude's user settings.
    @discardableResult
    public static func registerClaudeChannelHooks(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let sessionStartPath = claudeChannelHookPath(
                event: "SessionStart", fileManager: fileManager, bundle: bundle),
              let promptSubmitPath = claudeChannelHookPath(
                event: "UserPromptSubmit", fileManager: fileManager, bundle: bundle)
        else { return false }
        let url = claudeSettingsURL(
            fileManager: fileManager, environment: environment)
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
        } catch {
            return false
        }
        return withConfigurationLock(url: url) {
            let existing: Data?
            if fileManager.fileExists(atPath: url.path) {
                guard let contents = try? Data(contentsOf: url) else { return false }
                existing = contents
            } else {
                existing = nil
            }
            guard let merged = mergedClaudeChannelHookSettings(
                existing: existing,
                commandPaths: [
                    "SessionStart": sessionStartPath,
                    "UserPromptSubmit": promptSubmitPath,
                ])
            else { return false }
            do {
                if merged != existing {
                    try merged.write(to: url, options: .atomic)
                    _ = chmod(url.path, 0o600)
                }
                return true
            } catch {
                return false
            }
        }
    }

    static func removingOwnedClaudeChannelHooks(
        existing: Data
    ) -> (contents: Data?, removed: Bool) {
        guard var root = try? JSONSerialization.jsonObject(with: existing)
                as? [String: Any],
              var hooks = root["hooks"] as? [String: Any] else {
            return (existing, false)
        }
        var removed = false
        for event in channelHookEvents {
            guard let rawEntries = hooks[event] as? [Any] else { continue }
            let entries = rawEntries.compactMap { rawEntry -> Any? in
                guard let entry = rawEntry as? [String: Any],
                      let nested = entry["hooks"] as? [Any] else {
                    return rawEntry
                }
                let retained = nested.filter { rawHook in
                    guard let command = (rawHook as? [String: Any])?["command"]
                            as? String else { return true }
                    let owned = isOwnedClaudeHookCommand(command)
                    if owned { removed = true }
                    return !owned
                }
                guard !retained.isEmpty else { return nil }
                var updated = entry
                updated["hooks"] = retained
                return updated
            }
            if entries.isEmpty {
                hooks.removeValue(forKey: event)
            } else {
                hooks[event] = entries
            }
        }
        if hooks.isEmpty { root.removeValue(forKey: "hooks") }
        else { root["hooks"] = hooks }
        guard removed else { return (existing, false) }
        return (
            try? JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
            true)
    }

    private static func isOwnedClaudeHookCommand(_ command: String) -> Bool {
        guard command.hasPrefix(claudeHookOwnershipPrefix) else { return false }
        let script = String(command.dropFirst(claudeHookOwnershipPrefix.count))
        let path = unquotedShellPath(script)
        return !path.isEmpty && script == shellQuoted(path)
    }

    private static func managedClaudeHookCommand(_ commandPath: String) -> String {
        claudeHookOwnershipPrefix + shellQuoted(commandPath)
    }

    private static func isLegacyClaudeHookCommand(
        _ command: String, expectedPath: String
    ) -> Bool {
        canonicalPath(command) == canonicalPath(expectedPath)
    }

    private static func unquotedShellPath(_ value: String) -> String {
        guard value.count >= 2, value.first == "'", value.last == "'" else {
            return ""
        }
        return String(value.dropFirst().dropLast())
            .replacingOccurrences(of: "'\\''", with: "'")
    }

    static func mergedClaudeMCPJSON(
        existing: Data?, binaryPath: String
    ) -> Data? {
        var root: [String: Any] = [:]
        if let existing {
            guard let parsed = try? JSONSerialization.jsonObject(with: existing) as? [String: Any]
            else { return nil }
            root = parsed
        }
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        if let current = servers[serverName] as? [String: Any],
           !claudeServerIsOwned(current, binaryPath: binaryPath) {
            return nil
        }
        servers[serverName] = [
            "command": binaryPath,
            "env": [ownershipEnvironmentKey: ownershipIdentifier],
            "alwaysLoad": true,
        ]
        root["mcpServers"] = servers
        return try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    static func removingOwnedClaudeMCPJSON(
        existing: Data,
        binaryPath: String
    ) -> (contents: Data?, removed: Bool) {
        guard var root = try? JSONSerialization.jsonObject(with: existing)
                as? [String: Any],
              var servers = root["mcpServers"] as? [String: Any],
              let current = servers[serverName] as? [String: Any],
              claudeServerIsOwned(current, binaryPath: binaryPath) else {
            return (existing, false)
        }
        servers.removeValue(forKey: serverName)
        root["mcpServers"] = servers
        return (
            try? JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
            true)
    }

    private static func claudeServerIsOwned(
        _ server: [String: Any],
        binaryPath: String
    ) -> Bool {
        if let environment = server["env"] as? [String: Any],
           environment[ownershipEnvironmentKey] as? String
            == ownershipIdentifier {
            return true
        }
        guard let command = server["command"] as? String else { return false }
        return canonicalPath(command) == canonicalPath(binaryPath)
            || isKnownLegacyInstalledMCPPath(command)
    }

    // MARK: - External CLI installation lifecycle

    public static func externalInstallationStatus(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ExternalMCPInstallationStatus {
        guard let binary = mcpExecutablePath(
            fileManager: fileManager, bundle: bundle) else {
            return ExternalMCPInstallationStatus(
                codex: .unavailable,
                claude: .unavailable,
                claudeHooks: .unavailable)
        }
        let codexURL = codexConfigURL(
            fileManager: fileManager, environment: environment)
        let claudeURL = claudeMCPConfigURL(
            fileManager: fileManager, environment: environment)
        let hooksURL = claudeSettingsURL(
            fileManager: fileManager, environment: environment)
        return ExternalMCPInstallationStatus(
            codex: codexInstallationState(
                contents: try? String(contentsOf: codexURL, encoding: .utf8),
                binaryPath: binary,
                providerAvailable: CLIExecutableResolver.resolve(
                    .codex, fileManager: fileManager,
                    environment: environment) != nil),
            claude: claudeInstallationState(
                contents: try? Data(contentsOf: claudeURL),
                binaryPath: binary,
                providerAvailable: CLIExecutableResolver.resolve(
                    .claude, fileManager: fileManager,
                    environment: environment) != nil),
            claudeHooks: claudeHookInstallationState(
                contents: try? Data(contentsOf: hooksURL),
                providerAvailable: CLIExecutableResolver.resolve(
                    .claude, fileManager: fileManager,
                    environment: environment) != nil))
    }

    static func codexInstallationState(
        contents: String?,
        binaryPath: String,
        providerAvailable: Bool = true
    ) -> ExternalMCPComponentState {
        guard let contents else {
            return providerAvailable ? .notInstalled : .unavailable
        }
        let header = "[mcp_servers.\(serverName)]"
        let lines = contents.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == header
        }) else { return providerAvailable ? .notInstalled : .unavailable }
        var end = start + 1
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                if trimmed == "[mcp_servers.\(serverName).env]" {
                    end += 1
                    continue
                }
                break
            }
            end += 1
        }
        let block = lines[start..<end].joined(separator: "\n")
        guard codexBlockIsOwned(block, binaryPath: binaryPath) else {
            return .conflict
        }
        guard let command = codexCommandPath(in: block) else {
            return .invalidConfiguration
        }
        return canonicalPath(command) == canonicalPath(binaryPath)
            ? .installed : .stale
    }

    static func claudeInstallationState(
        contents: Data?,
        binaryPath: String,
        providerAvailable: Bool = true
    ) -> ExternalMCPComponentState {
        guard let contents else {
            return providerAvailable ? .notInstalled : .unavailable
        }
        guard let root = try? JSONSerialization.jsonObject(with: contents)
                as? [String: Any] else { return .invalidConfiguration }
        guard let rawServer = (root["mcpServers"] as? [String: Any])?[serverName]
        else { return providerAvailable ? .notInstalled : .unavailable }
        guard let server = rawServer as? [String: Any],
              let command = server["command"] as? String else {
            return .invalidConfiguration
        }
        guard claudeServerIsOwned(server, binaryPath: binaryPath) else {
            return .conflict
        }
        return canonicalPath(command) == canonicalPath(binaryPath)
            ? .installed : .stale
    }

    static func claudeHookInstallationState(
        contents: Data?,
        providerAvailable: Bool = true
    ) -> ExternalMCPComponentState {
        guard let contents else {
            return providerAvailable ? .notInstalled : .unavailable
        }
        guard let root = try? JSONSerialization.jsonObject(with: contents)
                as? [String: Any] else { return .invalidConfiguration }
        guard let hooks = root["hooks"] as? [String: Any] else {
            return providerAvailable ? .notInstalled : .unavailable
        }
        let installedEvents = channelHookEvents.filter { event in
            guard let entries = hooks[event] as? [Any] else { return false }
            return entries.contains { rawEntry in
                guard let entry = rawEntry as? [String: Any],
                      let nested = entry["hooks"] as? [Any] else { return false }
                return nested.contains { rawHook in
                    guard let command = (rawHook as? [String: Any])?["command"]
                            as? String else { return false }
                    return isOwnedClaudeHookCommand(command)
                }
            }
        }
        if installedEvents.count == channelHookEvents.count { return .installed }
        return installedEvents.isEmpty
            ? (providerAvailable ? .notInstalled : .unavailable)
            : .stale
    }

    public static func reconcileExternalInstallation(
        enabled: Bool,
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ExternalMCPReconciliationResult {
        var errors: [String] = []
        if enabled {
            _ = registerIfNeeded(
                fileManager: fileManager,
                bundle: bundle,
                environment: environment)
            let status = externalInstallationStatus(
                fileManager: fileManager,
                bundle: bundle,
                environment: environment)
            if CLIExecutableResolver.resolve(
                .codex, fileManager: fileManager,
                environment: environment) != nil, status.codex != .installed {
                errors.append("Codex MCP configuration was not installed because the existing infinitty entry is not owned by Infinitty or could not be written.")
            }
            if CLIExecutableResolver.resolve(
                .claude, fileManager: fileManager,
                environment: environment) != nil, status.claude != .installed {
                errors.append("Claude MCP configuration was not installed because the existing infinitty entry is not owned by Infinitty or could not be written.")
            } else if CLIExecutableResolver.resolve(
                .claude, fileManager: fileManager,
                environment: environment) != nil,
                status.claudeHooks != .installed {
                errors.append("Claude Channel hooks were not installed because the settings could not be safely merged or written.")
            }
        } else {
            errors = removeOwnedExternalIntegration(
                fileManager: fileManager,
                bundle: bundle,
                environment: environment)
        }
        return ExternalMCPReconciliationResult(
            status: externalInstallationStatus(
                fileManager: fileManager,
                bundle: bundle,
                environment: environment),
            errors: errors)
    }

    public static func installExternalIntegration(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ExternalMCPReconciliationResult {
        reconcileExternalInstallation(
            enabled: true,
            fileManager: fileManager,
            bundle: bundle,
            environment: environment)
    }

    public static func uninstallExternalIntegration(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ExternalMCPReconciliationResult {
        reconcileExternalInstallation(
            enabled: false,
            fileManager: fileManager,
            bundle: bundle,
            environment: environment)
    }

    private static func removeOwnedExternalIntegration(
        fileManager: FileManager,
        bundle: Bundle,
        environment: [String: String]
    ) -> [String] {
        let binary = mcpExecutablePath(
            fileManager: fileManager, bundle: bundle) ?? ""
        var errors: [String] = []
        let codexURL = codexConfigURL(
            fileManager: fileManager, environment: environment)
        if fileManager.fileExists(atPath: codexURL.path) {
            let succeeded = withConfigurationLock(url: codexURL) {
                guard let existing = try? String(
                    contentsOf: codexURL, encoding: .utf8) else { return false }
                let result = removingOwnedCodexConfigTOML(
                    existing: existing, binaryPath: binary)
                guard result.removed else { return true }
                do {
                    try result.contents.write(
                        to: codexURL, atomically: true, encoding: .utf8)
                    _ = chmod(codexURL.path, 0o600)
                    return true
                } catch { return false }
            }
            if !succeeded { errors.append("Could not remove the owned Codex MCP entry.") }
        }

        let claudeURL = claudeMCPConfigURL(
            fileManager: fileManager, environment: environment)
        if fileManager.fileExists(atPath: claudeURL.path) {
            let succeeded = withConfigurationLock(url: claudeURL) {
                guard let existing = try? Data(contentsOf: claudeURL) else {
                    return false
                }
                let result = removingOwnedClaudeMCPJSON(
                    existing: existing, binaryPath: binary)
                guard result.removed else { return true }
                guard let contents = result.contents else { return false }
                do {
                    try contents.write(to: claudeURL, options: .atomic)
                    _ = chmod(claudeURL.path, 0o600)
                    return true
                } catch { return false }
            }
            if !succeeded { errors.append("Could not remove the owned Claude MCP entry.") }
        }

        let hooksURL = claudeSettingsURL(
            fileManager: fileManager, environment: environment)
        if fileManager.fileExists(atPath: hooksURL.path) {
            let succeeded = withConfigurationLock(url: hooksURL) {
                guard let existing = try? Data(contentsOf: hooksURL) else {
                    return false
                }
                let result = removingOwnedClaudeChannelHooks(existing: existing)
                guard result.removed else { return true }
                guard let contents = result.contents else { return false }
                do {
                    try contents.write(to: hooksURL, options: .atomic)
                    _ = chmod(hooksURL.path, 0o600)
                    return true
                } catch { return false }
            }
            if !succeeded { errors.append("Could not remove the owned Claude Channel hooks.") }
        }
        return errors
    }

    /// Best-effort registration for whichever providers the user has
    /// actually installed. Never writes to user config if the matching
    /// CLI is missing — that prevents infinitty from leaving stray MCP
    /// entries behind when someone uninstalls Codex or Claude later.
    public static func registerIfNeeded(
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (codex: Bool, claude: Bool) {
        let codexURL = CLIExecutableResolver.resolve(
            .codex, fileManager: fileManager, environment: environment)
        let claudeURL = CLIExecutableResolver.resolve(
            .claude, fileManager: fileManager, environment: environment)
        let claudeRegistered = claudeURL != nil && registerWithClaude(
            fileManager: fileManager, bundle: bundle, environment: environment)
        if claudeURL != nil {
            _ = registerClaudeChannelHooks(
                fileManager: fileManager, bundle: bundle, environment: environment)
        }
        return (
            codex: codexURL != nil && registerWithCodex(
                fileManager: fileManager, bundle: bundle, environment: environment),
            claude: claudeRegistered
        )
    }

    private static func tomlQuoted(_ value: String) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func withConfigurationLock(
        url: URL,
        operation: () -> Bool
    ) -> Bool {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let lockPath = url.path + ".infinitty.lock"
        return executeWithConfigurationLock(
            openDescriptor: {
                open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            },
            acquireLock: { flock($0, LOCK_EX) },
            releaseDescriptor: {
                _ = flock($0, LOCK_UN)
                close($0)
            },
            operation: operation)
    }

    static func executeWithConfigurationLock(
        openDescriptor: () -> Int32,
        acquireLock: (Int32) -> Int32,
        releaseDescriptor: (Int32) -> Void,
        operation: () -> Bool
    ) -> Bool {
        let descriptor = openDescriptor()
        guard descriptor >= 0 else { return false }
        defer { releaseDescriptor(descriptor) }
        guard acquireLock(descriptor) == 0 else {
            return false
        }
        return operation()
    }
}
