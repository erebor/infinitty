import Darwin
import Foundation
import XCTest
@testable import InfinittyKit

final class ConversationQualityLogTests: XCTestCase {
    func testStoresMessagesAndAnalysesConfusionCapabilityAndDisputedSuccess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let conversation = "chat-test"

        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "Assistant",
            text: "Done, I set the clipboard successfully.")
        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "You",
            text: "It read my clipboard but couldn't set it despite saying it had.")
        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "Assistant",
            text: "I can't move the blue cursor because there is no tool.")
        log.recordTool(
            conversationID: conversation, surface: "voice",
            tool: "clipboard_action", phase: "start", argumentKeys: ["operation", "text"])
        log.recordTool(
            conversationID: conversation, surface: "voice",
            tool: "clipboard_action", phase: "done", argumentKeys: ["operation", "text"],
            result: "{\"ok\":false,\"error\":{\"code\":\"write_failed\"}}")

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 3)
        XCTAssertEqual(summary.toolCallCount, 1)
        XCTAssertEqual(summary.failedToolCallCount, 1)
        XCTAssertEqual(summary.signalCounts["success_claim_disputed"], 1)
        XCTAssertEqual(summary.signalCounts["capability_gap"], 2)
        XCTAssertEqual(summary.signalCounts["incorrect_capability_denial"], 1)
        XCTAssertEqual(summary.toolFailureCounts["clipboard_action"], 1)

        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "jsonl" }))
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(stored.contains("couldn't set it"))
        XCTAssertTrue(stored.contains("write_failed"))
    }

    func testLegacyTextualToolErrorsAreFailuresAndHistoryIsRotatedOffMain() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory,
            maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)

        log.recordTool(
            conversationID: "voice", surface: "voice", tool: "caption_cursor",
            phase: "done", argumentKeys: ["caption"],
            result: "Error: A cursor caption is required")
        for index in 0..<40 {
            log.recordMessage(
                conversationID: "chat", surface: "chat", role: "You",
                text: "message \(index) " + String(repeating: "x", count: 600))
        }

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 40)
        XCTAssertEqual(summary.toolCallCount, 1)
        XCTAssertEqual(summary.failedToolCallCount, 1)
        XCTAssertEqual(summary.toolFailureCounts["caption_cursor"], 1)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
        let retainedBytes = try files.reduce(0) { partial, url in
            partial + (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        XCTAssertLessThanOrEqual(retainedBytes, 4_096)
        XCTAssertGreaterThan(files.count, 1)
        let retained = try files.map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        XCTAssertTrue(retained.contains("message 39"))
        XCTAssertFalse(retained.contains("message 0 "))
    }

    func testRestartReplaysRawTailWrittenAfterCheckpoint() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = ConversationQualityLog(directoryURL: directory)
        first.recordMessage(
            conversationID: "chat", surface: "chat", role: "You", text: "first")
        XCTAssertEqual(first.summary().messageCount, 1)

        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "jsonl" }))
        let tail = ConversationQualityEvent(
            timestamp: Date(), conversationID: "chat", surface: "chat",
            kind: "message", role: "You", text: "second", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(tail)
        data.append(0x0A)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()

        let restarted = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(restarted.summary().messageCount, 2)
    }

    func testRecoveryCheckpointsValidTailBeforeDestructiveRetention() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let seed = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 8_192)
        for index in 0..<3 {
            seed.recordMessage(
                conversationID: "seed", surface: "chat", role: "You",
                text: "seed \(index) " + String(repeating: "s", count: 600),
                timestamp: timestamp)
        }
        XCTAssertEqual(seed.summary().eventCount, 3)

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let oldest = try XCTUnwrap(files.first)
        let tail = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "uncheckpointed tail",
            tool: nil, toolPhase: nil, toolSucceeded: nil,
            toolErrorCode: nil, argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var tailData = try encoder.encode(tail)
        tailData.append(0x0A)
        let handle = try FileHandle(forWritingTo: oldest)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: tailData)
        try handle.close()

        let interrupted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertEqual(interrupted.summary().eventCount, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldest.path))

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 4)
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 1_024).summary().eventCount,
            4)
    }

    func testFailedRecoveryCheckpointPausesRawWritesWithinRetentionBounds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        for index in 0..<20 {
            log.recordMessage(
                conversationID: "blocked", surface: "chat", role: "You",
                text: "must not grow raw storage \(index) "
                    + String(repeating: "b", count: 600))
        }
        XCTAssertEqual(log.summary().eventCount, 0)
        let rawBytes = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
            .reduce(0) { partial, url in
                partial + (try url.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
        XCTAssertEqual(rawBytes, 0)
        XCTAssertLessThanOrEqual(rawBytes, 1_024)
    }

    func testTransientInitialCheckpointFailureRetriesReplacementAsInitialRecovery() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let name = "2026-08-27.jsonl"
        let markerID = UUID().uuidString.lowercased()
        let checkpoint: [String: Any] = [
            "summary": [
                "eventCount": 0, "messageCount": 0, "toolCallCount": 0,
                "failedToolCallCount": 0, "signalCounts": [:],
                "toolFailureCounts": [:],
            ],
            "processedBytes": [:],
            "legacyUnresolvedSegments": [],
            "legacyDiscardedSegmentCount": 0,
            "legacyDiscardedSegmentIDs": [markerID],
        ]
        try JSONSerialization.data(withJSONObject: checkpoint).write(
            to: directory.appendingPathComponent("quality-summary.json"))
        let markerDirectory = directory.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
        try FileManager.default.createDirectory(
            at: markerDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "originalName": name, "phase": "quarantined",
        ]).write(to: markerDirectory.appendingPathComponent(
            markerID + ".marker"))
        let event = ConversationQualityEvent(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            conversationID: "replacement", surface: "chat", kind: "message",
            role: "You", text: "retry me", tool: nil, toolPhase: nil,
            toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
            signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var eventData = try encoder.encode(event)
        eventData.append(0x0A)
        try eventData.write(to: directory.appendingPathComponent(name))

        var shouldFail = true
        let log = ConversationQualityLog(
            directoryURL: directory,
            persistData: { data, url in
                if shouldFail {
                    shouldFail = false
                    throw CocoaError(.fileWriteNoPermission)
                }
                try data.write(to: url, options: .atomic)
            })
        XCTAssertEqual(log.summary().eventCount, 1)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 0)
        XCTAssertEqual(log.summary().eventCount, 1)
    }

    func testNoOpRetentionDoesNotWriteASecondEventCheckpoint() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstEventCheckpoint = expectation(
            description: "first event checkpoint")
        let redundantEventCheckpoint = expectation(
            description: "no redundant event checkpoint")
        redundantEventCheckpoint.isInverted = true
        let lock = NSLock()
        var eventCheckpointWrites = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            persistData: { data, url in
                let object = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any]
                let summary = object?["summary"] as? [String: Any]
                if summary?["eventCount"] as? Int == 1 {
                    lock.lock()
                    eventCheckpointWrites += 1
                    let count = eventCheckpointWrites
                    lock.unlock()
                    if count == 1 {
                        firstEventCheckpoint.fulfill()
                    } else {
                        redundantEventCheckpoint.fulfill()
                    }
                }
                try data.write(to: url, options: .atomic)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "one ordinary event")
        wait(for: [firstEventCheckpoint], timeout: 2)
        wait(for: [redundantEventCheckpoint], timeout: 0.25)
        lock.lock()
        let finalWriteCount = eventCheckpointWrites
        lock.unlock()
        XCTAssertEqual(finalWriteCount, 1)
    }

    func testSingleOversizedMessageIsTruncatedWithinRetentionBounds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory,
            maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        log.recordMessage(
            conversationID: "chat", surface: "chat", role: "You",
            text: String(repeating: "large private diagnostic ", count: 10_000))
        XCTAssertEqual(log.summary().messageCount, 1)

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
        let bytes = try files.reduce(0) {
            $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        XCTAssertLessThanOrEqual(bytes, 4_096)
        for file in files {
            XCTAssertLessThanOrEqual(
                try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0,
                1_024)
        }
        let storedURL = try XCTUnwrap(files.first)
        let stored = try String(contentsOf: storedURL, encoding: .utf8)
        XCTAssertTrue(stored.contains("truncated for local diagnostic retention"))
    }

    func testLegacyRawToolLifecycleCountsOnlyItsTerminalEvent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let base = Date(timeIntervalSince1970: 1)
        let events = [
            ConversationQualityEvent(
                timestamp: base, conversationID: "voice", surface: "voice",
                kind: "tool", role: nil, text: nil, tool: "cursor_action",
                toolPhase: "start", toolSucceeded: nil, toolErrorCode: nil,
                argumentKeys: ["x", "y"], signals: []),
            ConversationQualityEvent(
                timestamp: base.addingTimeInterval(1), conversationID: "voice",
                surface: "voice", kind: "tool", role: nil, text: nil,
                tool: "cursor_action", toolPhase: "done", toolSucceeded: true,
                toolErrorCode: nil, argumentKeys: ["x", "y"], signals: []),
        ]
        let data = try events.reduce(into: Data()) { output, event in
            output.append(try encoder.encode(event))
            output.append(0x0A)
        }
        try data.write(to: directory.appendingPathComponent("1970-01-01.jsonl"))

        let log = ConversationQualityLog(directoryURL: directory)
        let summary = log.summary()
        XCTAssertEqual(summary.eventCount, 1)
        XCTAssertEqual(summary.toolCallCount, 1)
    }

    func testLegacySummaryMigrationPreservesRotatedHistoryWithoutRecountingRawFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let legacy = ConversationQualitySummary(
            eventCount: 80, messageCount: 70, toolCallCount: 10,
            failedToolCallCount: 3, signalCounts: ["confusion": 9],
            toolFailureCounts: [
                "clipboard_action": 3,
                String(repeating: "legacy_unknown", count: 1_000): 4,
            ])
        let retained = ConversationQualityEvent(
            timestamp: Date(timeIntervalSince1970: 1),
            conversationID: "chat", surface: "chat",
            kind: "message", role: "You", text: "already counted",
            tool: nil, toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var retainedData = try encoder.encode(retained)
        retainedData.append(0x0A)
        let retainedURL = directory.appendingPathComponent("2026-08-26-12.jsonl")
        try retainedData.write(to: retainedURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2)],
            ofItemAtPath: retainedURL.path)
        try JSONEncoder().encode(legacy).write(
            to: directory.appendingPathComponent("quality-summary.json"))

        let migrated = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(migrated.summary().eventCount, 80)
        XCTAssertEqual(migrated.summary().toolFailureCounts, [
            "clipboard_action": 3, "unknown_tool": 4,
        ])
        migrated.recordMessage(
            conversationID: "chat", surface: "chat", role: "You", text: "new")
        XCTAssertEqual(migrated.summary().eventCount, 81)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            81)
    }

    func testLegacyMigrationReplaysSameSecondBackdatedRawTailByStorageOrder() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let legacy = ConversationQualitySummary(
            eventCount: 12, messageCount: 12, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:])
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(legacy).write(to: summaryURL)
        let tail = ConversationQualityEvent(
            timestamp: Date(timeIntervalSince1970: 1),
            conversationID: "chat", surface: "chat", kind: "message",
            role: "You", text: "raw tail", tool: nil, toolPhase: nil,
            toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(tail)
        data.append(0x0A)
        let tailURL = directory.appendingPathComponent("2026-08-26.jsonl")
        try data.write(to: tailURL)
        let sameFilesystemSecond = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes(
            [.modificationDate: sameFilesystemSecond],
            ofItemAtPath: tailURL.path)
        try FileManager.default.setAttributes(
            [.creationDate: sameFilesystemSecond.addingTimeInterval(1)],
            ofItemAtPath: tailURL.path)
        try FileManager.default.setAttributes(
            [.modificationDate: sameFilesystemSecond], ofItemAtPath: summaryURL.path)

        let migrated = ConversationQualityLog(directoryURL: directory).summary()
        XCTAssertEqual(migrated.eventCount, 13)
        XCTAssertEqual(migrated.messageCount, 13)
    }

    func testLegacyMigrationMarksSameSecondExistingTailUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let segmentURL = directory.appendingPathComponent("2026-08-26.jsonl")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func encodedLine(_ text: String) throws -> Data {
            var data = try encoder.encode(ConversationQualityEvent(
                timestamp: Date(timeIntervalSince1970: 1),
                conversationID: "chat", surface: "chat", kind: "message",
                role: "You", text: text, tool: nil, toolPhase: nil,
                toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
                signals: []))
            data.append(0x0A)
            return data
        }
        try encodedLine("already counted").write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: segmentURL.path)
        let legacy = ConversationQualitySummary(
            eventCount: 12, messageCount: 12, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:])
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(legacy).write(to: summaryURL)
        let handle = try FileHandle(forWritingTo: segmentURL)
        try handle.seekToEnd()
        func encodedLine(_ text: String, timestamp: Date) throws -> Data {
            var data = try encoder.encode(ConversationQualityEvent(
                timestamp: timestamp,
                conversationID: "chat", surface: "chat", kind: "message",
                role: "You", text: text, tool: nil, toolPhase: nil,
                toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
                signals: []))
            data.append(0x0A)
            return data
        }
        let summaryDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let collapsedSecond = Date(
            timeIntervalSince1970: summaryDate.timeIntervalSince1970.rounded(.down))
        try handle.write(contentsOf: encodedLine(
            "first crash tail", timestamp: collapsedSecond))
        try handle.write(contentsOf: encodedLine(
            "second crash tail", timestamp: collapsedSecond))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: summaryDate.addingTimeInterval(3)],
            ofItemAtPath: segmentURL.path)

        let migrated = ConversationQualityLog(directoryURL: directory).summary()
        XCTAssertEqual(migrated.eventCount, 12)
        XCTAssertEqual(migrated.messageCount, 12)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory)
                .legacyUnresolvedSegmentCount(),
            1)
    }

    func testLegacyMigrationMarksBackdatedExistingTailUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let segmentURL = directory.appendingPathComponent("2026-08-26.jsonl")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func line(_ text: String, _ timestamp: Date) throws -> Data {
            var data = try encoder.encode(ConversationQualityEvent(
                timestamp: timestamp,
                conversationID: "chat", surface: "chat", kind: "message",
                role: "You", text: text, tool: nil, toolPhase: nil,
                toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
                signals: []))
            data.append(0x0A)
            return data
        }
        try line("already counted", Date(timeIntervalSince1970: 1_000))
            .write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: segmentURL.path)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 20, messageCount: 20, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let handle = try FileHandle(forWritingTo: segmentURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: line(
            "imported first", Date(timeIntervalSince1970: 10)))
        try handle.write(contentsOf: line(
            "imported second", Date(timeIntervalSince1970: 20)))
        try handle.close()
        let summaryDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        try FileManager.default.setAttributes(
            [.modificationDate: summaryDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)

        let migrated = ConversationQualityLog(directoryURL: directory).summary()
        XCTAssertEqual(migrated.eventCount, 20)
        XCTAssertEqual(migrated.messageCount, 20)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory)
                .legacyUnresolvedSegmentCount(),
            1)
    }

    func testLegacyMigrationMarksEqualCreationTimeUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let sharedTime = Date(timeIntervalSince1970: 100)
        let segmentURL = directory.appendingPathComponent("2026-08-26.jsonl")
        let event = ConversationQualityEvent(
            timestamp: sharedTime, conversationID: "chat", surface: "chat",
            kind: "message", role: "You", text: "ambiguous", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(event)
        data.append(0x0A)
        try data.write(to: segmentURL)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 4, messageCount: 4, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        try FileManager.default.setAttributes(
            [.creationDate: sharedTime, .modificationDate: sharedTime],
            ofItemAtPath: segmentURL.path)
        try FileManager.default.setAttributes(
            [.modificationDate: sharedTime], ofItemAtPath: summaryURL.path)

        let log = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(log.summary().eventCount, 4)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
    }

    func testLegacyMigrationMarksMalformedNewSegmentUnresolvedAcrossRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 6, messageCount: 6, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-08-27.jsonl")
        try Data("not-json\n".utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)

        let migrated = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(migrated.summary().eventCount, 6)
        XCTAssertEqual(migrated.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory)
                .legacyUnresolvedSegmentCount(),
            1)
    }

    func testLegacyMigrationMarksInjectedReadFailureUnresolvedAcrossRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 3, messageCount: 3, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-08-27.jsonl")
        try Data("valid bytes hidden by injected read failure\n".utf8)
            .write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let migrated = ConversationQualityLog(
            directoryURL: directory,
            readData: { url in
                if url.lastPathComponent == segmentURL.lastPathComponent {
                    throw CocoaError(.fileReadNoPermission)
                }
                return try Data(contentsOf: url)
            })
        XCTAssertEqual(migrated.summary().eventCount, 3)
        XCTAssertEqual(migrated.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory)
                .legacyUnresolvedSegmentCount(),
            1)
    }

    func testRetentionPreservesUnresolvedLegacyEvidence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let segmentURL = directory.appendingPathComponent("2026-08-26.jsonl")
        try Data("ambiguous legacy bytes\n".utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: segmentURL.path)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        try FileManager.default.setAttributes(
            [.modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        for index in 0..<12 {
            log.recordMessage(
                conversationID: "new", surface: "chat", role: "You",
                text: "\(index)-" + String(repeating: "x", count: 400),
                timestamp: Date(timeIntervalSince1970: 2_000 + Double(index)))
        }
        _ = log.summary()

        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
    }

    func testUnresolvedLegacyEvidenceUsesBoundedQuarantine() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        for index in 0..<4 {
            let url = directory.appendingPathComponent("2026-08-2\(index).jsonl")
            try Data(String(repeating: "invalid", count: 60).utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        _ = log.summary()
        let retainedBytes = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
            .reduce(0) {
                $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
        XCTAssertLessThanOrEqual(retainedBytes, 256)
        XCTAssertGreaterThan(log.legacyDiscardedSegmentCountValue(), 0)
        XCTAssertEqual(
            log.legacyUnresolvedSegmentCount()
                + log.legacyDiscardedSegmentCountValue(),
            4)
    }

    func testQuarantineDeletionFailureKeepsEvidenceUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        var evidenceURLs: [URL] = []
        for index in 0..<4 {
            let url = directory.appendingPathComponent("2026-08-1\(index).jsonl")
            evidenceURLs.append(url)
            try Data(String(repeating: "invalid", count: 60).utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeData: { _ in throw CocoaError(.fileWriteNoPermission) })
        _ = log.summary()

        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 4)
        XCTAssertEqual(log.legacyDiscardedSegmentCountValue(), 0)
        let quarantine = directory.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
        let quarantinedEvidence = (try? FileManager.default.contentsOfDirectory(
            at: quarantine, includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "evidence"
            } ?? []
        let retainedOriginals = evidenceURLs.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        XCTAssertEqual(retainedOriginals.count + quarantinedEvidence.count, 4)
    }

    func testPreparedDiscardMarkerNeverCountsOrReplaysAnUnmovedSegment() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        for index in 0..<4 {
            let url = directory.appendingPathComponent("2026-06-0\(index).jsonl")
            try Data(String(repeating: "invalid", count: 60).utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        let interrupted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            moveData: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            removeMarkerData: { _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertEqual(interrupted.summary().eventCount, 1)
        XCTAssertEqual(interrupted.legacyUnresolvedSegmentCount(), 4)
        XCTAssertEqual(interrupted.legacyDiscardedSegmentCountValue(), 0)
        for index in 0..<6 {
            interrupted.recordMessage(
                conversationID: "live", surface: "chat", role: "You",
                text: "message \(index)")
        }
        _ = interrupted.summary()
        let markerDirectory = directory.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
        let preparedMarkers = (try? FileManager.default.contentsOfDirectory(
            at: markerDirectory, includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "marker"
            } ?? []
        XCTAssertEqual(preparedMarkers.count, 1)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 16_384)
        XCTAssertEqual(restarted.summary().eventCount, 7)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 4)
        XCTAssertEqual(restarted.legacyDiscardedSegmentCountValue(), 0)
    }

    func testRecoveredEvidenceDoesNotResetLiveReplacementOffset() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-04-01.jsonl")
        try Data(String(repeating: "invalid", count: 60).utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        var evidenceRemovalFailures = 0
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeData: { url in
                if url.pathExtension == "evidence",
                   evidenceRemovalFailures < 5 {
                    evidenceRemovalFailures += 1
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            })
        XCTAssertEqual(log.summary().eventCount, 1)
        let formatter = ISO8601DateFormatter()
        let replacementDate = try XCTUnwrap(
            formatter.date(from: "2026-04-01T12:00:00Z"))
        log.recordMessage(
            conversationID: "live", surface: "chat", role: "You",
            text: "same-day replacement", timestamp: replacementDate)
        XCTAssertEqual(log.summary().eventCount, 2)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
    }

    func testDelayedEvidenceDeletionDoesNotReplayCheckpointedReplacement() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-04-04.jsonl")
        try Data(repeating: 0x78, count: 300).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        var allowEvidenceRemoval = false
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeData: { url in
                if url.pathExtension == "evidence", !allowEvidenceRemoval {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            })
        XCTAssertEqual(log.summary().eventCount, 1)
        let replacementDate = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-04-04T12:00:00Z"))
        log.recordMessage(
            conversationID: "live", surface: "chat", role: "You",
            text: "checkpointed replacement", timestamp: replacementDate)
        XCTAssertEqual(log.summary().eventCount, 2)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeData: { url in
                if url.pathExtension == "evidence", !allowEvidenceRemoval {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            })
        XCTAssertEqual(restarted.summary().eventCount, 2)
        let tailEvent = ConversationQualityEvent(
            timestamp: replacementDate.addingTimeInterval(1),
            conversationID: "live", surface: "chat", kind: "message",
            role: "You", text: "crash tail", tool: nil, toolPhase: nil,
            toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
            signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var tailData = try encoder.encode(tailEvent)
        tailData.append(0x0A)
        tailData.append(contentsOf: Data("damaged complete record\n".utf8))
        let afterDamageEvent = ConversationQualityEvent(
            timestamp: replacementDate.addingTimeInterval(2),
            conversationID: "live", surface: "chat", kind: "message",
            role: "You", text: "valid after damage", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        tailData.append(contentsOf: try encoder.encode(afterDamageEvent))
        tailData.append(0x0A)
        tailData.append(contentsOf: Data("damaged crash remainder".utf8))
        let tailHandle = try FileHandle(forWritingTo: segmentURL)
        try tailHandle.seekToEnd()
        try tailHandle.write(contentsOf: tailData)
        try tailHandle.close()
        allowEvidenceRemoval = true
        let recovered = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        XCTAssertEqual(recovered.summary().eventCount, 4)
        XCTAssertEqual(recovered.legacyUnresolvedSegmentCount(), 1)
        let recoveredAgain = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        XCTAssertEqual(recoveredAgain.summary().eventCount, 4)
        XCTAssertEqual(recoveredAgain.legacyUnresolvedSegmentCount(), 1)
    }

    func testCheckpointedReplacementIdentityMismatchRemainsUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-04-05.jsonl")
        try Data(repeating: 0x78, count: 300).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let keepEvidence: (URL) throws -> Void = { url in
            if url.pathExtension == "evidence" {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        }
        let replacementDate = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-04-05T12:00:00Z"))
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024, removeData: keepEvidence)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "live", surface: "chat", role: "You",
            text: "checkpointed replacement", timestamp: replacementDate)
        XCTAssertEqual(log.summary().eventCount, 2)

        try FileManager.default.removeItem(at: segmentURL)
        let alienEvent = ConversationQualityEvent(
            timestamp: replacementDate.addingTimeInterval(1),
            conversationID: "alien", surface: "chat", kind: "message",
            role: "You", text: "must not replay", tool: nil, toolPhase: nil,
            toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
            signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var alienData = try encoder.encode(alienEvent)
        alienData.append(0x0A)
        try alienData.write(to: segmentURL)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        XCTAssertEqual(restarted.summary().eventCount, 2)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
    }

    func testRotatedReplacementIdentityPreventsReplayAfterEvidenceDeletion() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-04-06.jsonl")
        try Data(repeating: 0x78, count: 300).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let keepEvidence: (URL) throws -> Void = { url in
            if url.pathExtension == "evidence" {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        }
        let migrated = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024, removeData: keepEvidence)
        XCTAssertEqual(migrated.summary().eventCount, 1)

        let timestamp = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-04-06T12:00:00Z"))
        let externalEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You",
            text: String(repeating: "x", count: 700),
            tool: nil, toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var framedEvent = Data([0x0A])
        framedEvent.append(contentsOf: try encoder.encode(externalEvent))
        framedEvent.append(0x0A)
        XCTAssertGreaterThan(framedEvent.count, 800)
        XCTAssertLessThanOrEqual(framedEvent.count, 1_024)
        let externalData = framedEvent
        let externalCount = 1
        var injected = false
        let writer = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 8_192, removeData: keepEvidence,
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: externalData)
            })
        writer.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local rotated event", timestamp: timestamp)
        let expectedCount = 2 + externalCount
        XCTAssertEqual(writer.summary().eventCount, expectedCount)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 8_192)
        XCTAssertEqual(restarted.summary().eventCount, expectedCount)
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 8_192).summary().eventCount,
            expectedCount)
    }

    func testEqualLengthExternalReplacementRemainsUnresolvedDuringLiveRecovery() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-04-02.jsonl")
        let otherURL = directory.appendingPathComponent("2026-04-03.jsonl")
        let formatter = ISO8601DateFormatter()
        let replacementDate = try XCTUnwrap(
            formatter.date(from: "2026-04-02T12:00:00Z"))
        let replacementEvent = ConversationQualityEvent(
            timestamp: replacementDate, conversationID: "live-race",
            surface: "chat", kind: "message", role: "You",
            text: "trigger recovery", tool: nil, toolPhase: nil,
            toolSucceeded: nil, toolErrorCode: nil, argumentKeys: nil,
            signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var replacementEventData = try encoder.encode(replacementEvent)
        replacementEventData.append(0x0A)
        let externalPrefix = Data(repeating: 0x78, count: 120)
        let originalData = Data(
            repeating: 0x78,
            count: externalPrefix.count + replacementEventData.count)
        try originalData.write(to: segmentURL)
        try originalData.write(to: otherURL)
        for url in [segmentURL, otherURL] {
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        var evidenceRemovalFailures = 0
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 2_048,
            removeData: { url in
                if url.pathExtension == "evidence",
                   evidenceRemovalFailures < 4 {
                    evidenceRemovalFailures += 1
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: url)
            },
            beforeDataFileOpen: { url in
                guard url.lastPathComponent == segmentURL.lastPathComponent,
                      !FileManager.default.fileExists(atPath: url.path) else {
                    return
                }
                try? externalPrefix.write(to: url)
            },
            readFileIdentity: { _ in nil })
        log.recordMessage(
            conversationID: "live-race", surface: "chat", role: "You",
            text: "trigger recovery", timestamp: replacementDate)
        _ = log.summary()

        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(log.legacyDiscardedSegmentCountValue(), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
    }

    func testConcurrentLogInstancesAppendCompleteDistinctJSONLines() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024 * 1_024,
            maximumTotalBytes: 2 * 1_024 * 1_024)
        let second = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024 * 1_024,
            maximumTotalBytes: 2 * 1_024 * 1_024)
        let group = DispatchGroup()
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<100 {
            group.enter()
            DispatchQueue.global().async {
                first.recordMessage(
                    conversationID: "first", surface: "chat", role: "You",
                    text: "first-\(index)", timestamp: timestamp)
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                second.recordMessage(
                    conversationID: "second", surface: "chat", role: "You",
                    text: "second-\(index)", timestamp: timestamp)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        _ = first.summary()
        _ = second.summary()

        let logFiles = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil).filter {
                $0.pathExtension == "jsonl"
            }
        let lines = try logFiles.flatMap { url in
            try Data(contentsOf: url).split(separator: 0x0A)
        }
        XCTAssertEqual(lines.count, 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try lines.map {
            try decoder.decode(ConversationQualityEvent.self, from: Data($0))
        }
        XCTAssertEqual(Set(events.compactMap(\.text)).count, 200)
        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024 * 1_024,
            maximumTotalBytes: 2 * 1_024 * 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 200)
    }

    func testAppendDescriptorDoesNotOverwriteAWriterAfterSeek() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let externalEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "external append", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var externalData = try encoder.encode(externalEvent)
        externalData.append(0x0A)
        var injected = false
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: externalData)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "main append", timestamp: timestamp)
        _ = log.summary()

        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil).first {
                $0.pathExtension == "jsonl"
            })
        let lines = try Data(contentsOf: file).split(separator: 0x0A)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try lines.map {
            try decoder.decode(ConversationQualityEvent.self, from: Data($0))
        }
        XCTAssertEqual(
            Set(events.compactMap(\.text)),
            Set(["external append", "main append"]))
        XCTAssertEqual(log.summary().eventCount, 2)
        let restarted = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(restarted.summary().eventCount, 2)
    }

    func testMalformedInterveningAppendPreservesLocalAggregateAcrossRestart() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var injected = false
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data("partial".utf8))
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "must remain aggregated",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(log.summary().eventCount, 1)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)

        let restarted = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(restarted.summary().eventCount, 1)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
    }

    func testInterveningValidEventAndLocalEventSurviveDamageBetweenThem() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let externalEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "valid before damage",
            tool: nil, toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var interveningData = try encoder.encode(externalEvent)
        interveningData.append(0x0A)
        interveningData.append(contentsOf: Data("partial".utf8))
        var injected = false
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: interveningData)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "valid after damage", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)

        let restarted = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(restarted.summary().eventCount, 2)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
    }

    func testValidEventCreatedBeforeOpenIsAggregatedExactlyOnce() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let externalEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "created before open",
            tool: nil, toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var externalData = Data([0x0A])
        externalData.append(contentsOf: try encoder.encode(externalEvent))
        externalData.append(0x0A)
        var injected = false
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileOpen: { url in
                guard !injected else { return }
                injected = true
                try? externalData.write(to: url)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local append", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            2)
    }

    func testSameSizeChangedReplacementBeforeOpenIsMarkedUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var openNumber = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      let original = try? Data(contentsOf: url),
                      var replacement = String(
                        data: original, encoding: .utf8) else { return }
                replacement = replacement.replacingOccurrences(
                    of: "\"text\":\"first\"",
                    with: "\"text\":\"alien\"")
                guard let replacementData = replacement.data(using: .utf8),
                      replacementData.count == original.count else { return }
                try? FileManager.default.removeItem(at: url)
                try? replacementData.write(to: url)
            })
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "first", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            2)
    }

    func testIdenticalReplacementPrefixIsNotDoubleCounted() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var openNumber = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      let original = try? Data(contentsOf: url) else { return }
                try? FileManager.default.removeItem(at: url)
                try? original.write(to: url)
            })
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "checkpointed", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 0)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            2)
    }

    func testCopiedReplacementPrefixReplaysOnlyItsNewTail() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let tailEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "new copied tail", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var tailData = Data([0x0A])
        tailData.append(contentsOf: try encoder.encode(tailEvent))
        tailData.append(0x0A)
        var openNumber = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      var replacement = try? Data(contentsOf: url) else { return }
                replacement.append(tailData)
                try? FileManager.default.removeItem(at: url)
                try? replacement.write(to: url)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "checkpointed", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 3)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 0)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            3)
    }

    func testUnavailableIdentityMarksExistingReplacementUnresolved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var openNumber = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      let original = try? Data(contentsOf: url),
                      var replacement = String(
                        data: original, encoding: .utf8) else { return }
                replacement = replacement.replacingOccurrences(
                    of: "\"text\":\"first\"",
                    with: "\"text\":\"alien\"")
                guard let replacementData = replacement.data(using: .utf8) else {
                    return
                }
                try? FileManager.default.removeItem(at: url)
                try? replacementData.write(to: url)
            },
            readFileIdentity: { _ in nil })
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "first", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            2)
    }

    func testAmbiguousReplacementBoundarySurvivesFinalCheckpointFailure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var openNumber = 0
        var replacementInjected = false
        var replacementCheckpointWrites = 0
        var finalCheckpointFailed = false
        let failedFinalCheckpoint = expectation(
            description: "final checkpoint write failed")
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { data, url in
                if replacementInjected {
                    replacementCheckpointWrites += 1
                    let object = try? JSONSerialization.jsonObject(
                        with: data) as? [String: Any]
                    let discardedIDs = object?[
                        "legacyDiscardedSegmentIDs"] as? [String]
                    if discardedIDs?.isEmpty == false,
                       !finalCheckpointFailed {
                        finalCheckpointFailed = true
                        failedFinalCheckpoint.fulfill()
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
                try data.write(to: url, options: .atomic)
            },
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      let original = try? Data(contentsOf: url),
                      var replacement = String(
                        data: original, encoding: .utf8) else { return }
                replacement = replacement.replacingOccurrences(
                    of: "\"text\":\"first\"",
                    with: "\"text\":\"alien\"")
                guard let replacementData = replacement.data(using: .utf8) else {
                    return
                }
                try? FileManager.default.removeItem(at: url)
                try? replacementData.write(to: url)
                replacementInjected = true
            })
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "first", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        wait(for: [failedFinalCheckpoint], timeout: 2)
        XCTAssertEqual(replacementCheckpointWrites, 3)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 2)
        XCTAssertEqual(restarted.legacyDiscardedSegmentCountValue(), 1)
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 1_024).summary().eventCount,
            2)
    }

    func testRotatedAmbiguousReplacementBoundarySurvivesCheckpointFailure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var openNumber = 0
        var replacementInjected = false
        var replacementCheckpointWrites = 0
        var finalCheckpointFailed = false
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let externalEvents = (0..<3).map { index in
            ConversationQualityEvent(
                timestamp: timestamp, conversationID: "external-\(index)",
                surface: "chat", kind: "message", role: "You",
                text: "retained external event \(index) "
                    + String(repeating: "v", count: 180),
                tool: nil, toolPhase: nil, toolSucceeded: nil,
                toolErrorCode: nil, argumentKeys: nil, signals: [])
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var externalData = Data()
        for event in externalEvents {
            externalData.append(0x0A)
            externalData.append(try encoder.encode(event))
            externalData.append(0x0A)
        }
        let failedFinalCheckpoint = expectation(
            description: "rotated final checkpoint write failed")
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { data, url in
                if replacementInjected {
                    replacementCheckpointWrites += 1
                    let object = try? JSONSerialization.jsonObject(
                        with: data) as? [String: Any]
                    let summary = object?["summary"] as? [String: Any]
                    if summary?["eventCount"] as? Int == 5,
                       !finalCheckpointFailed {
                        finalCheckpointFailed = true
                        failedFinalCheckpoint.fulfill()
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
                try data.write(to: url, options: .atomic)
            },
            beforeDataFileOpen: { url in
                openNumber += 1
                guard openNumber == 2,
                      let original = try? Data(contentsOf: url),
                      var replacement = String(
                        data: original, encoding: .utf8) else { return }
                replacement = replacement.replacingOccurrences(
                    of: "\"text\":\"first\"",
                    with: "\"text\":\"alien\"")
                guard let replacementData = replacement.data(using: .utf8) else {
                    return
                }
                try? FileManager.default.removeItem(at: url)
                try? replacementData.write(to: url)
                replacementInjected = true
            },
            beforeDataFileAppend: { url in
                guard replacementInjected,
                      let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: externalData)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "first", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local", timestamp: timestamp)
        wait(for: [failedFinalCheckpoint], timeout: 2)
        XCTAssertEqual(replacementCheckpointWrites, 3)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 5)
        XCTAssertEqual(restarted.legacyDiscardedSegmentCountValue(), 1)
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 1_024).summary().eventCount,
            5)
    }

    func testMalformedInterveningAppendKeepsLocalEventAfterCheckpointFailure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var injected = false
        let interrupted = ConversationQualityLog(
            directoryURL: directory,
            persistData: { data, url in
                let object = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any]
                let summary = object?["summary"] as? [String: Any]
                if summary?["eventCount"] as? Int == 1 {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try data.write(to: url, options: .atomic)
            },
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data("partial".utf8))
            })
        interrupted.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "survives failed checkpoint",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(interrupted.summary().eventCount, 1)

        let restarted = ConversationQualityLog(directoryURL: directory)
        XCTAssertEqual(restarted.summary().eventCount, 1)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil).first {
                $0.pathExtension == "jsonl"
            })
        let lines = try Data(contentsOf: file).split(separator: 0x0A)
        XCTAssertEqual(lines.count, 2)
    }

    func testInterveningReplayReadFailureFailsClosedWithoutDoubleCounting() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let externalEvent = ConversationQualityEvent(
            timestamp: timestamp, conversationID: "external", surface: "chat",
            kind: "message", role: "You", text: "external append", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var externalData = try encoder.encode(externalEvent)
        externalData.append(0x0A)
        var injected = false
        let log = ConversationQualityLog(
            directoryURL: directory,
            readData: { url in
                if url.pathExtension == "jsonl" {
                    throw CocoaError(.fileReadNoPermission)
                }
                return try Data(contentsOf: url)
            },
            beforeDataFileAppend: { url in
                guard !injected else { return }
                injected = true
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: externalData)
            })
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "local append", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        XCTAssertEqual(
            ConversationQualityLog(directoryURL: directory).summary().eventCount,
            1)
    }

    func testPostSelectionGrowthRotatesBeforeWritingTheFramedLocalRecord() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var appendNumber = 0
        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 8_192,
            beforeDataFileOpen: { url in
                guard url.lastPathComponent.hasSuffix("-1.jsonl"),
                      !FileManager.default.fileExists(atPath: url.path) else {
                    return
                }
                try? Data(repeating: 0x79, count: 974).write(to: url)
            },
            beforeDataFileAppend: { url in
                appendNumber += 1
                guard appendNumber == 2,
                      let size = try? url.resourceValues(
                        forKeys: [.fileSizeKey]).fileSize else { return }
                let growth = max(1, 1_024 - size - 50)
                guard let handle = try? FileHandle(forWritingTo: url) else {
                    return
                }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(repeating: 0x78, count: growth))
            })
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "first", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 1)
        log.recordMessage(
            conversationID: "main", surface: "chat", role: "You",
            text: "must rotate", timestamp: timestamp)
        XCTAssertEqual(log.summary().eventCount, 2)

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]).filter {
                $0.pathExtension == "jsonl"
            }
        XCTAssertEqual(files.count, 3)
        let sizes = try files.map {
            try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 1_024 })
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 8_192).summary().eventCount,
            2)
    }

    func testConcurrentSelectionHonorsFileAndTotalRetentionCaps() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        let second = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        let group = DispatchGroup()
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<40 {
            group.enter()
            DispatchQueue.global().async {
                first.recordMessage(
                    conversationID: "first", surface: "chat", role: "You",
                    text: "first-\(index)-" + String(repeating: "x", count: 700),
                    timestamp: timestamp)
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                second.recordMessage(
                    conversationID: "second", surface: "chat", role: "You",
                    text: "second-\(index)-" + String(repeating: "y", count: 700),
                    timestamp: timestamp)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        _ = first.summary()
        _ = second.summary()

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]).filter {
                $0.pathExtension == "jsonl"
            }
        let sizes = try files.map {
            try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 1_024 })
        XCTAssertLessThanOrEqual(sizes.reduce(0, +), 1_024)
        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 80)
    }

    func testLegacyScalarReceiptCoverageIgnoresPendingOriginals() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let markerDirectory = directory.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
        try FileManager.default.createDirectory(
            at: markerDirectory, withIntermediateDirectories: true)
        let pendingName = "2026-03-01.jsonl"
        try Data("still present\n".utf8).write(
            to: directory.appendingPathComponent(pendingName))
        try Data(pendingName.utf8).write(
            to: markerDirectory.appendingPathComponent("000-pending.marker"))
        try Data("2026-03-02.jsonl".utf8).write(
            to: markerDirectory.appendingPathComponent("fff-completed.marker"))
        let summary: [String: Any] = [
            "summary": [
                "eventCount": 1, "messageCount": 1, "toolCallCount": 0,
                "failedToolCallCount": 0, "signalCounts": [:],
                "toolFailureCounts": [:],
            ],
            "processedBytes": [pendingName: 14],
            "legacyUnresolvedSegments": [pendingName],
            "legacyDiscardedSegmentCount": 1,
            "legacyDiscardedSegmentIDs": [],
        ]
        try JSONSerialization.data(withJSONObject: summary).write(
            to: directory.appendingPathComponent("quality-summary.json"))

        let log = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 16_384)
        XCTAssertEqual(log.summary().eventCount, 1)
        XCTAssertEqual(log.legacyDiscardedSegmentCountValue(), 1)
        XCTAssertEqual(log.legacyUnresolvedSegmentCount(), 1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(pendingName).path))
    }

    func testFailedCheckpointDefersDiscardAndPreservesMalformedReplacement() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-02-01.jsonl")
        try Data(String(repeating: "invalid", count: 60).utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let interrupted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertEqual(interrupted.legacyDiscardedSegmentCountValue(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
        try Data("malformed replacement\n".utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(2),
             .modificationDate: checkpointDate.addingTimeInterval(2)],
            ofItemAtPath: segmentURL.path)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        XCTAssertEqual(restarted.summary().eventCount, 1)
        XCTAssertEqual(restarted.legacyDiscardedSegmentCountValue(), 0)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
    }

    func testCheckpointedReceiptPreservesMalformedSameNameReplacement() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        let segmentURL = directory.appendingPathComponent("2026-02-02.jsonl")
        try Data(String(repeating: "invalid", count: 60).utf8).write(to: segmentURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(1),
             .modificationDate: checkpointDate.addingTimeInterval(1)],
            ofItemAtPath: segmentURL.path)
        let markerRemovalFailure: (URL) throws -> Void = { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let migrated = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeMarkerData: markerRemovalFailure)
        let discarded = migrated.legacyDiscardedSegmentCountValue()
        XCTAssertEqual(discarded, 1)
        try Data("malformed checkpointed replacement\n".utf8).write(to: segmentURL)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeMarkerData: markerRemovalFailure)
        XCTAssertEqual(restarted.summary().eventCount, 1)
        XCTAssertEqual(restarted.legacyDiscardedSegmentCountValue(), discarded)
        XCTAssertEqual(restarted.legacyUnresolvedSegmentCount(), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: segmentURL.path))
    }

    func testCheckpointedReceiptNeverRecountsAReusedNameAcrossRestarts() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        for index in 0..<4 {
            let url = directory.appendingPathComponent("2026-05-0\(index).jsonl")
            try Data(String(repeating: "invalid", count: 60).utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        let markerRemovalFailure: (URL) throws -> Void = { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let migrated = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeMarkerData: markerRemovalFailure)
        let discarded = migrated.legacyDiscardedSegmentCountValue()
        XCTAssertGreaterThan(discarded, 0)

        let reusedURL = directory.appendingPathComponent("2026-05-00.jsonl")
        let reusedEvent = ConversationQualityEvent(
            timestamp: Date(), conversationID: "reused", surface: "chat",
            kind: "message", role: "You", text: "new conversation", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var reusedData = try encoder.encode(reusedEvent)
        reusedData.append(0x0A)
        try reusedData.write(to: reusedURL)

        let firstRestart = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeMarkerData: markerRemovalFailure)
        XCTAssertEqual(firstRestart.summary().eventCount, 2)
        XCTAssertEqual(firstRestart.legacyDiscardedSegmentCountValue(), discarded)
        let secondRestart = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            removeMarkerData: markerRemovalFailure)
        XCTAssertEqual(secondRestart.summary().eventCount, 2)
        XCTAssertEqual(secondRestart.legacyDiscardedSegmentCountValue(), discarded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reusedURL.path))
    }

    func testFailedRecoveryCheckpointDefersDiscardUntilDurableRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let summaryURL = directory.appendingPathComponent("quality-summary.json")
        try JSONEncoder().encode(ConversationQualitySummary(
            eventCount: 1, messageCount: 1, toolCallCount: 0,
            failedToolCallCount: 0, signalCounts: [:], toolFailureCounts: [:]))
            .write(to: summaryURL)
        let checkpointDate = try XCTUnwrap(summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
        for index in 0..<4 {
            let url = directory.appendingPathComponent("2026-07-1\(index).jsonl")
            try Data(String(repeating: "invalid", count: 60).utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.creationDate: checkpointDate.addingTimeInterval(1),
                 .modificationDate: checkpointDate.addingTimeInterval(1)],
                ofItemAtPath: url.path)
        }
        let migrated = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024,
            persistData: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        _ = migrated.summary()
        XCTAssertEqual(migrated.legacyDiscardedSegmentCountValue(), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil).filter {
                $0.pathExtension == "jsonl"
            }.count, 4)

        let reusedURL = directory.appendingPathComponent("2026-07-10.jsonl")
        let reusedEvent = ConversationQualityEvent(
            timestamp: Date(), conversationID: "reused", surface: "chat",
            kind: "message", role: "You", text: "new conversation", tool: nil,
            toolPhase: nil, toolSucceeded: nil, toolErrorCode: nil,
            argumentKeys: nil, signals: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var reusedData = try encoder.encode(reusedEvent)
        reusedData.append(0x0A)
        try reusedData.write(to: reusedURL)
        try FileManager.default.setAttributes(
            [.creationDate: checkpointDate.addingTimeInterval(2),
             .modificationDate: checkpointDate.addingTimeInterval(2)],
            ofItemAtPath: reusedURL.path)

        let restarted = ConversationQualityLog(
            directoryURL: directory, maximumFileBytes: 1_024,
            maximumTotalBytes: 1_024)
        let discarded = restarted.legacyDiscardedSegmentCountValue()
        XCTAssertGreaterThan(discarded, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reusedURL.path))
        XCTAssertEqual(restarted.summary().eventCount, 2)
        XCTAssertEqual(
            ConversationQualityLog(
                directoryURL: directory, maximumFileBytes: 1_024,
                maximumTotalBytes: 1_024)
                .legacyDiscardedSegmentCountValue(),
            discarded)
        let markerDirectory = directory.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerDirectory.path))
    }

    func testOversizedToolMetadataIsBoundedWithinFileAndRetentionCaps() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory,
            maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        log.recordTool(
            conversationID: String(repeating: "conversation", count: 5_000),
            surface: String(repeating: "surface", count: 5_000),
            tool: String(repeating: "tool", count: 10_000), phase: "done",
            argumentKeys: (0..<1_000).map {
                "key-\($0)-" + String(repeating: "x", count: 2_000)
            }, result: "{\"ok\":true}")
        XCTAssertEqual(log.summary().toolCallCount, 1)

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
        let sizes = try files.map {
            try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 1_024 })
        XCTAssertLessThanOrEqual(sizes.reduce(0, +), 4_096)
    }

    func testJSONEscapingCannotExceedTheEncodedFileCap() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory,
            maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)
        log.recordMessage(
            conversationID: "chat", surface: "chat", role: "assistant",
            text: String(repeating: "\n\t\u{0001}", count: 10_000))
        log.recordTool(
            conversationID: "voice", surface: "voice", tool: "cursor_action",
            phase: "done",
            argumentKeys: Array(repeating: String(repeating: "\n", count: 2_000), count: 20),
            result: "{\"ok\":true}")
        XCTAssertEqual(log.summary().eventCount, 2)

        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
        let sizes = try files.map {
            try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 1_024 })
        XCTAssertLessThanOrEqual(sizes.reduce(0, +), 4_096)
    }

    @MainActor
    func testUnknownToolFailuresCollapseToOneBoundedAggregateEntry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        for index in 0..<200 {
            log.recordTool(
                conversationID: "voice", surface: "voice",
                tool: "invented_tool_\(index)", phase: "done", argumentKeys: [],
                result: "{\"ok\":false,\"error\":{\"code\":\"unknown\"}}")
        }
        let summary = log.summary()
        XCTAssertEqual(summary.toolFailureCounts, ["unknown_tool": 200])

        let result = try await FloatingCursorToolHandler(
            conversationQualityLog: log).conversation_quality([:])
        XCTAssertLessThan(result.utf8.count, 8_192)
        XCTAssertTrue(result.contains("unknown_tool"))
        XCTAssertFalse(result.contains("invented_tool_199"))
    }

    @MainActor
    func testEveryChatMessageAppendFlowsIntoLocalQualityLog() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto],
            conversationQualityLog: log)

        assistant.mergeVoiceConversation([
            VoiceTranscriptTurn(
                id: "u1", role: "user", text: "It can't draw on screen.",
                timestamp: Date(timeIntervalSince1970: 1)),
            VoiceTranscriptTurn(
                id: "a1", role: "assistant", text: "I can annotate that now.",
                timestamp: Date(timeIntervalSince1970: 2)),
        ])
        assistant.mergeVoiceConversation([
            VoiceTranscriptTurn(
                id: "u1", role: "user", text: "It can't draw on screen.",
                timestamp: Date(timeIntervalSince1970: 1)),
        ])

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 2)
        XCTAssertEqual(summary.signalCounts["capability_gap"], 1)
    }

    @MainActor
    func testConversationQualityToolReturnsAggregateWithoutMessageContents() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        log.recordMessage(
            conversationID: "voice-test", surface: "voice", role: "user",
            text: "The private message body")
        let handler = FloatingCursorToolHandler(conversationQualityLog: log)

        let raw = try await handler.conversation_quality([:])
        let result = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["messages"] as? Int, 1)
        XCTAssertEqual(result["storage"] as? String, "private_local")
        XCTAssertEqual(result["legacy_unresolved_segments"] as? Int, 0)
        XCTAssertEqual(result["legacy_discarded_segments"] as? Int, 0)
        XCTAssertFalse(raw.contains("The private message body"))
        XCTAssertNil(result["log_directory"])
        XCTAssertFalse(raw.contains(directory.path))
    }

    @MainActor
    func testConversationQualityToolDoesNotBlockMainActorDuringLogContention() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent(".quality.lock")
        var descriptor = Darwin.open(
            lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)
        defer {
            if descriptor >= 0 {
                _ = flock(descriptor, LOCK_UN)
                Darwin.close(descriptor)
            }
        }

        var synchronousReadCount = 0
        let handler = FloatingCursorToolHandler(
            conversationQualityLog: ConversationQualityLog(
                directoryURL: directory,
                synchronousReadObserver: { synchronousReadCount += 1 }))
        let started = expectation(description: "quality request started")
        let response = Task { @MainActor in
            started.fulfill()
            return try await handler.conversation_quality([:])
        }
        await fulfillment(of: [started], timeout: 1)

        let mainActorAdvanced = expectation(
            description: "main actor remains responsive")
        Task { @MainActor in mainActorAdvanced.fulfill() }
        await fulfillment(of: [mainActorAdvanced], timeout: 1)

        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        Darwin.close(descriptor)
        descriptor = -1
        let raw = try await response.value
        XCTAssertTrue(raw.contains(#""ok":true"#))
        XCTAssertEqual(synchronousReadCount, 0)
    }

    func testDirectoryLockRetriesInterruptedAcquisitionAndClosesDescriptor() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let counterLock = NSLock()
        var shouldInterrupt = true
        var interruptions = 0
        var acquisitions = 0
        var closes = 0
        let log = ConversationQualityLog(
            directoryURL: directory,
            lockOperation: { descriptor, operation in
                counterLock.lock()
                if operation == LOCK_EX, shouldInterrupt {
                    shouldInterrupt = false
                    interruptions += 1
                    counterLock.unlock()
                    errno = EINTR
                    return -1
                }
                counterLock.unlock()
                let result = flock(descriptor, operation)
                if result == 0, operation == LOCK_EX {
                    counterLock.lock()
                    acquisitions += 1
                    counterLock.unlock()
                }
                return result
            },
            closeOperation: { descriptor in
                counterLock.lock()
                closes += 1
                counterLock.unlock()
                return Darwin.close(descriptor)
            })
        log.recordMessage(
            conversationID: "eintr", surface: "chat", role: "You",
            text: "retained after interrupted lock")
        XCTAssertEqual(log.summary().eventCount, 1)

        counterLock.lock()
        let observedInterruptions = interruptions
        let observedAcquisitions = acquisitions
        let observedCloses = closes
        counterLock.unlock()
        XCTAssertEqual(observedInterruptions, 1)
        XCTAssertGreaterThan(observedAcquisitions, 0)
        XCTAssertEqual(observedCloses, observedAcquisitions)

        let lockURL = directory.appendingPathComponent(".quality.lock")
        let probe = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(probe, 0)
        guard probe >= 0 else { return }
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(flock(probe, LOCK_UN), 0)
        Darwin.close(probe)
    }
}
