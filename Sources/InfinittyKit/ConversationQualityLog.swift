import Foundation

struct ConversationQualityEvent: Codable, Equatable {
    let timestamp: Date
    let conversationID: String
    let surface: String
    let kind: String
    let role: String?
    let text: String?
    let tool: String?
    let toolPhase: String?
    let toolSucceeded: Bool?
    let toolErrorCode: String?
    let argumentKeys: [String]?
    let signals: [String]
}

struct ConversationQualitySummary: Codable, Equatable {
    let eventCount: Int
    let messageCount: Int
    let toolCallCount: Int
    let failedToolCallCount: Int
    let signalCounts: [String: Int]
    let toolFailureCounts: [String: Int]
}

enum ConversationQualityAnalyzer {
    static func signals(
        role: String, text: String, previousAssistantText: String?
    ) -> [String] {
        let value = text.lowercased()
        var result = Set<String>()
        let uncertainty = [
            "i don't understand", "i do not understand", "not sure", "unclear",
            "confused", "what do you mean", "can't find", "cannot find", "couldn't find",
        ]
        if uncertainty.contains(where: value.contains) { result.insert("confusion") }

        let gapTerms = [
            "no tool", "tool unavailable", "can't use", "cannot use", "couldn't use",
            "can't move", "cannot move", "can't draw", "cannot draw", "couldn't set",
            "not supported", "doesn't support", "does not support", "lacking",
        ]
        if gapTerms.contains(where: value.contains) { result.insert("capability_gap") }
        if value.contains("permission"),
           ["can't", "cannot", "couldn't", "denied", "missing", "need"]
            .contains(where: value.contains) {
            result.insert("permission_block")
        }

        if role.lowercased() != "you" && role.lowercased() != "user" {
            let incorrectDenials = [
                "can't move the blue cursor", "cannot move the blue cursor",
                "can't draw", "cannot draw", "can't set the clipboard",
                "cannot set the clipboard", "clipboard write is unavailable",
                "cursor captions are unavailable", "can't add a caption",
            ]
            if incorrectDenials.contains(where: value.contains) {
                result.insert("incorrect_capability_denial")
            }
        } else if let prior = previousAssistantText?.lowercased() {
            let disputes = [
                "but couldn't", "but it couldn't", "but didn't", "but it didn't",
                "despite saying", "said it had", "says it did", "it failed",
            ]
            let successClaims = [
                "done", "success", "set", "wrote", "opened", "created", "enabled",
                "can ", "has permission", "granted",
            ]
            if disputes.contains(where: value.contains),
               successClaims.contains(where: prior.contains) {
                result.insert("success_claim_disputed")
            }
        }
        return result.sorted()
    }
}

/// Private, append-only local diagnostics for Chat and realtime voice. Message
/// text is retained because the user explicitly asked for conversation-quality
/// analysis; tool payload values are deliberately excluded.
final class ConversationQualityLog: @unchecked Sendable {
    static let shared = ConversationQualityLog()

    let directoryURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var previousAssistantText: [String: String] = [:]

    init(
        directoryURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let support = fileManager.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directoryURL = support
                .appendingPathComponent("Infinitty", isDirectory: true)
                .appendingPathComponent("ConversationLogs", isDirectory: true)
        }
    }

    func recordMessage(
        conversationID: String,
        surface: String,
        role: String,
        text: String,
        timestamp: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        let prior = previousAssistantText[conversationID]
        let signals = ConversationQualityAnalyzer.signals(
            role: role, text: text, previousAssistantText: prior)
        let normalizedRole = role.lowercased()
        if normalizedRole != "you" && normalizedRole != "user" {
            previousAssistantText[conversationID] = text
        }
        appendLocked(ConversationQualityEvent(
            timestamp: timestamp, conversationID: conversationID,
            surface: surface, kind: "message", role: role, text: text,
            tool: nil, toolPhase: nil, toolSucceeded: nil,
            toolErrorCode: nil, argumentKeys: nil, signals: signals))
    }

    func recordTool(
        conversationID: String,
        surface: String,
        tool: String,
        phase: String,
        argumentKeys: [String],
        result: Any? = nil,
        errorMessage: String? = nil,
        timestamp: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        let outcome = Self.toolOutcome(
            phase: phase, result: result, errorMessage: errorMessage)
        appendLocked(ConversationQualityEvent(
            timestamp: timestamp, conversationID: conversationID,
            surface: surface, kind: "tool", role: nil, text: nil,
            tool: tool, toolPhase: phase, toolSucceeded: outcome.succeeded,
            toolErrorCode: outcome.errorCode,
            argumentKeys: argumentKeys.sorted(),
            signals: outcome.succeeded == false ? ["tool_failure"] : []))
    }

    func summary() -> ConversationQualitySummary {
        lock.lock()
        defer { lock.unlock() }
        let events = readEventsLocked()
        var signals: [String: Int] = [:]
        var failures: [String: Int] = [:]
        for event in events {
            for signal in event.signals { signals[signal, default: 0] += 1 }
            if event.kind == "tool", event.toolSucceeded == false, let tool = event.tool {
                failures[tool, default: 0] += 1
            }
        }
        return ConversationQualitySummary(
            eventCount: events.count,
            messageCount: events.filter { $0.kind == "message" }.count,
            toolCallCount: events.filter { $0.kind == "tool" }.count,
            failedToolCallCount: events.filter {
                $0.kind == "tool" && $0.toolSucceeded == false
            }.count,
            signalCounts: signals,
            toolFailureCounts: failures)
    }

    private func appendLocked(_ event: ConversationQualityEvent) {
        do {
            try fileManager.createDirectory(
                at: directoryURL, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let url = logURL(for: event.timestamp)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var data = try encoder.encode(event)
            data.append(0x0A)
            if !fileManager.fileExists(atPath: url.path) {
                fileManager.createFile(
                    atPath: url.path, contents: nil,
                    attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Diagnostics must never break or leak into the user's conversation.
        }
    }

    private func readEventsLocked() -> [ConversationQualityEvent] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path }
            .flatMap { url -> [ConversationQualityEvent] in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
                return text.split(separator: "\n").compactMap { line in
                    try? decoder.decode(
                        ConversationQualityEvent.self, from: Data(line.utf8))
                }
            }
    }

    private func logURL(for date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return directoryURL.appendingPathComponent(formatter.string(from: date) + ".jsonl")
    }

    private static func toolOutcome(
        phase: String, result: Any?, errorMessage: String?
    ) -> (succeeded: Bool?, errorCode: String?) {
        if phase == "error" { return (false, errorMessage.map { _ in "runtime_error" }) }
        guard phase == "done" else { return (nil, nil) }
        let object: [String: Any]?
        if let value = result as? [String: Any] {
            object = value
        } else if let value = result as? String,
                  let data = value.data(using: .utf8) {
            object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        } else {
            object = nil
        }
        let succeeded = object?["ok"] as? Bool ?? true
        let errorCode = (object?["error"] as? [String: Any])?["code"] as? String
        return (succeeded, errorCode)
    }
}
