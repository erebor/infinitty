import Darwin
import Foundation

/// Composer `!` prefix: run a shell command in Chat with no model turn.
///
/// Typing `!` at the start of the prompt stays in the Chat composer. Submit
/// runs `/bin/zsh -c` in the Chat workspace and returns the output into the
/// transcript. Deleting the `!` leaves bash mode. Do not restyle or remount
/// the prompt editor for this prefix — that steals first responder.
enum ComposerBashMode {
    static let timeout: TimeInterval = 30
    static let maxOutputBytes = 64 * 1024

    struct RunResult: Equatable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool

        var succeeded: Bool { !timedOut && exitCode == 0 }

        var displayText: String {
            var parts: [String] = []
            if timedOut { parts.append("timed out after \(Int(timeout))s") }
            let body = [stdout, stderr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            parts.append(body.isEmpty ? "(no output)" : body)
            if !timedOut, exitCode != 0 {
                parts.append("exit \(exitCode)")
            }
            return parts.joined(separator: "\n")
        }
    }

    static func isActive(_ input: String) -> Bool {
        input.hasPrefix("!")
    }

    /// Command after the leading `!`, trimmed. `nil` when bash mode is off.
    /// An empty string means the user typed only `!`.
    static func command(in input: String) -> String? {
        guard isActive(input) else { return nil }
        return String(input.dropFirst())
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Execute `command` in `cwd` via `/bin/zsh -c`. Does not talk to a
    /// terminal pane or a model.
    static func run(
        command: String,
        cwd: String,
        timeout: TimeInterval = timeout,
        maxOutputBytes: Int = maxOutputBytes
    ) -> RunResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-f", "-c", command]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        let path = env["PATH"] ?? ""
        if !path.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + path
        }
        proc.environment = env
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return RunResult(
                exitCode: -1, stdout: "",
                stderr: error.localizedDescription, timedOut: false)
        }

        let lock = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            proc.waitUntilExit()
            lock.signal()
        }
        let timedOut = lock.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            proc.terminate()
            _ = lock.wait(timeout: .now() + 0.4)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = lock.wait(timeout: .now() + 0.2)
            }
        }

        return RunResult(
            exitCode: timedOut ? 124 : proc.terminationStatus,
            stdout: capped(
                String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(),
                       as: UTF8.self),
                maxOutputBytes),
            stderr: capped(
                String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(),
                       as: UTF8.self),
                maxOutputBytes),
            timedOut: timedOut)
    }

    private static func capped(_ text: String, _ maxBytes: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > maxBytes else { return text }
        let sliced = data.prefix(maxBytes)
        let head = String(decoding: sliced, as: UTF8.self)
        return head + "\n… truncated (\(data.count) bytes)"
    }
}
