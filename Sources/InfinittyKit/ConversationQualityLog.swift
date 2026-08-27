import Darwin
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

struct ConversationQualitySnapshot: Equatable {
    let summary: ConversationQualitySummary
    let legacyUnresolvedSegmentCount: Int
    let legacyDiscardedSegmentCount: Int
}

private struct ConversationQualityCheckpoint: Codable {
    let summary: ConversationQualitySummary
    let processedBytes: [String: Int]
    let legacyUnresolvedSegments: [String]?
    let legacyDiscardedSegmentCount: Int?
    let legacyDiscardedSegmentIDs: [String]?
    let legacyCheckpointedReplacementIdentities: [String: String]?
}

private struct ConversationQualityDiscardMarker: Codable {
    let originalName: String
    let phase: String?
}

private struct ConversationQualityRecordScan {
    let events: [ConversationQualityEvent]
    let hasDamage: Bool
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

/// Private, rotated local diagnostics for Chat and realtime voice. Message text
/// is retained because the user explicitly asked for conversation-quality
/// analysis; tool payload values are deliberately excluded. Disk work and
/// aggregation stay on a dedicated serial queue, never the AppKit main actor.
final class ConversationQualityLog: @unchecked Sendable {
    static let shared = ConversationQualityLog()

    let directoryURL: URL
    private let fileManager: FileManager
    private let ioQueue: DispatchQueue
    private let analysisLock = NSLock()
    private let maximumFileBytes: Int
    private let maximumTotalBytes: Int
    private let maximumMessageBytes: Int
    private let maximumMetadataBytes: Int
    private let maximumArgumentKeys: Int
    private let readData: (URL) throws -> Data
    private let removeData: (URL) throws -> Void
    private let moveData: (URL, URL) throws -> Void
    private let persistData: (Data, URL) throws -> Void
    private let removeMarkerData: (URL) throws -> Void
    private let beforeDataFileOpen: ((URL) -> Void)?
    private let beforeDataFileAppend: ((URL) -> Void)?
    private let readFileIdentity: ((URL) -> String?)?
    private let synchronousReadObserver: (() -> Void)?
    private let lockOperation: (Int32, Int32) -> Int32
    private let closeOperation: (Int32) -> Int32
    private var previousAssistantText: [String: String] = [:]
    private var conversationRecency: [String: UInt64] = [:]
    private var conversationClock: UInt64 = 0
    private var aggregateLoaded = false
    private var recoveryCheckpointReady = false
    private var isInitialRecovery = false
    private var hasCompletedInitialRecovery = false
    private var loadedBareLegacySummary = false
    private var aggregateEventCount = 0
    private var aggregateMessageCount = 0
    private var aggregateToolCallCount = 0
    private var aggregateFailedToolCallCount = 0
    private var aggregateSignalCounts: [String: Int] = [:]
    private var aggregateToolFailureCounts: [String: Int] = [:]
    private var processedBytes: [String: Int] = [:]
    private var processCreatedFileIdentities: [String: String] = [:]
    private var legacyUnresolvedSegments = Set<String>()
    private var legacyDiscardedBaselineCount = 0
    private var legacyDiscardedSegmentIDs = Set<String>()
    private var legacyCheckpointedReplacementIdentities: [String: String] = [:]

    init(
        directoryURL: URL? = nil,
        fileManager: FileManager = .default,
        maximumFileBytes: Int = 5 * 1_024 * 1_024,
        maximumTotalBytes: Int = 128 * 1_024 * 1_024,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        removeData: ((URL) throws -> Void)? = nil,
        moveData: ((URL, URL) throws -> Void)? = nil,
        persistData: ((Data, URL) throws -> Void)? = nil,
        removeMarkerData: ((URL) throws -> Void)? = nil,
        beforeDataFileOpen: ((URL) -> Void)? = nil,
        beforeDataFileAppend: ((URL) -> Void)? = nil,
        readFileIdentity: ((URL) -> String?)? = nil,
        synchronousReadObserver: (() -> Void)? = nil,
        lockOperation: @escaping (Int32, Int32) -> Int32 = {
            descriptor, operation in flock(descriptor, operation)
        },
        closeOperation: @escaping (Int32) -> Int32 = Darwin.close
    ) {
        self.fileManager = fileManager
        self.maximumFileBytes = max(1_024, maximumFileBytes)
        self.maximumTotalBytes = max(self.maximumFileBytes, maximumTotalBytes)
        self.maximumMessageBytes = max(
            128, min(
                64 * 1_024,
                self.maximumFileBytes / 2,
                self.maximumTotalBytes / 2))
        self.maximumMetadataBytes = max(
            32, min(512, self.maximumFileBytes / 16))
        self.maximumArgumentKeys = max(
            1, min(16, self.maximumFileBytes / 256))
        self.readData = readData
        self.removeData = removeData ?? { try fileManager.removeItem(at: $0) }
        self.moveData = moveData ?? { try fileManager.moveItem(at: $0, to: $1) }
        self.persistData = persistData ?? { data, url in
            try data.write(to: url, options: .atomic)
        }
        self.removeMarkerData = removeMarkerData
            ?? { try fileManager.removeItem(at: $0) }
        self.beforeDataFileOpen = beforeDataFileOpen
        self.beforeDataFileAppend = beforeDataFileAppend
        self.readFileIdentity = readFileIdentity
        self.synchronousReadObserver = synchronousReadObserver
        self.lockOperation = lockOperation
        self.closeOperation = closeOperation
        self.ioQueue = DispatchQueue(
            label: "com.jasonkneen.infinitty.conversation-quality",
            qos: .utility)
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
        ioQueue.async { [weak self] in self?.loadAggregateIfNeeded() }
    }

    func recordMessage(
        conversationID: String,
        surface: String,
        role: String,
        text: String,
        timestamp: Date = Date()
    ) {
        let boundedConversationID = Self.boundedUTF8(
            conversationID, limit: maximumMetadataBytes)
        let analysisText = Self.boundedUTF8(
            text, limit: min(8_192, maximumMessageBytes))
        analysisLock.lock()
        let prior = previousAssistantText[boundedConversationID]
        let signals = ConversationQualityAnalyzer.signals(
            role: role, text: analysisText, previousAssistantText: prior)
        let normalizedRole = role.lowercased()
        if normalizedRole != "you" && normalizedRole != "user" {
            previousAssistantText[boundedConversationID] = Self.boundedUTF8(
                text, limit: min(4_096, maximumMessageBytes))
            conversationClock &+= 1
            conversationRecency[boundedConversationID] = conversationClock
            evictInactiveConversationAnalysis()
        }
        analysisLock.unlock()
        enqueue(ConversationQualityEvent(
            timestamp: timestamp,
            conversationID: boundedConversationID,
            surface: Self.boundedUTF8(surface, limit: maximumMetadataBytes),
            kind: "message",
            role: Self.boundedUTF8(role, limit: maximumMetadataBytes),
            text: Self.boundedUTF8(text, limit: maximumMessageBytes),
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
        guard phase != "start" else { return }
        let outcome = Self.toolOutcome(
            phase: phase, result: result, errorMessage: errorMessage)
        enqueue(ConversationQualityEvent(
            timestamp: timestamp,
            conversationID: Self.boundedUTF8(
                conversationID, limit: maximumMetadataBytes),
            surface: Self.boundedUTF8(surface, limit: maximumMetadataBytes),
            kind: "tool", role: nil, text: nil,
            tool: Self.canonicalToolName(tool),
            toolPhase: Self.boundedUTF8(phase, limit: maximumMetadataBytes),
            toolSucceeded: outcome.succeeded,
            toolErrorCode: outcome.errorCode.map {
                Self.boundedUTF8($0, limit: maximumMetadataBytes)
            },
            argumentKeys: argumentKeys.prefix(maximumArgumentKeys).map {
                Self.boundedUTF8($0, limit: maximumMetadataBytes)
            }.sorted(),
            signals: outcome.succeeded == false ? ["tool_failure"] : []))
    }

    func summary() -> ConversationQualitySummary {
        synchronousReadObserver?()
        return ioQueue.sync {
            (try? withDirectoryLock {
                refreshAggregateLocked()
                return aggregateSummary()
            }) ?? aggregateSummary()
        }
    }

    func summaryAsync() async -> ConversationQualitySummary {
        await snapshotAsync().summary
    }

    func snapshotAsync() async -> ConversationQualitySnapshot {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: ConversationQualitySnapshot(
                        summary: ConversationQualitySummary(
                            eventCount: 0, messageCount: 0, toolCallCount: 0,
                            failedToolCallCount: 0, signalCounts: [:],
                            toolFailureCounts: [:]),
                        legacyUnresolvedSegmentCount: 0,
                        legacyDiscardedSegmentCount: 0))
                    return
                }
                let snapshot = (try? self.withDirectoryLock {
                    self.refreshAggregateLocked()
                    return self.aggregateSnapshot()
                }) ?? self.aggregateSnapshot()
                continuation.resume(returning: snapshot)
            }
        }
    }

    /// Returns a small chronological slice of the private JSONL journal for
    /// conversational continuity. This deliberately exposes message text only;
    /// tool payload values remain excluded from storage and replay.
    func recentMessagesAsync(
        surface: String,
        limit: Int = 24,
        maximumBytes: Int = 16 * 1_024
    ) async -> [ConversationQualityEvent] {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let messages = (try? self.withDirectoryLock {
                    self.recentMessagesLocked(
                        surface: surface,
                        limit: max(1, min(limit, 100)),
                        maximumBytes: max(256, min(maximumBytes, 64 * 1_024)))
                }) ?? []
                continuation.resume(returning: messages)
            }
        }
    }

    func legacyUnresolvedSegmentCount() -> Int {
        synchronousReadObserver?()
        return ioQueue.sync {
            (try? withDirectoryLock {
                refreshAggregateLocked()
                return legacyUnresolvedSegments.count
            }) ?? legacyUnresolvedSegments.count
        }
    }

    func legacyDiscardedSegmentCountValue() -> Int {
        synchronousReadObserver?()
        return ioQueue.sync {
            (try? withDirectoryLock {
                refreshAggregateLocked()
                return legacyDiscardedBaselineCount
                    + legacyDiscardedSegmentIDs.count
            }) ?? (legacyDiscardedBaselineCount
                + legacyDiscardedSegmentIDs.count)
        }
    }

    private func enqueue(_ event: ConversationQualityEvent) {
        ioQueue.async { [weak self] in self?.append(event) }
    }

    private func append(_ event: ConversationQualityEvent) {
        do {
            try withDirectoryLock {
                refreshAggregateLocked()
                guard recoveryCheckpointReady else { return }
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                var storedEvent = event
                var data = try encoder.encode(storedEvent)
                if data.count + 2 > maximumFileBytes {
                    storedEvent = compactStorageEvent(from: event)
                    data = try encoder.encode(storedEvent)
                }
                guard data.count + 2 <= maximumFileBytes else { return }
                data.insert(0x0A, at: data.startIndex)
                data.append(0x0A)
                var selectedURL: URL?
                var selectedHandle: FileHandle?
                var expectedOffset = 0
                var replayOffset = 0
                var shouldInvokeAppendHook = true
                for _ in 0..<8 {
                    let candidateURL = logURL(
                        for: event.timestamp, anticipatedBytes: data.count)
                    let existedBeforeOpenHook = fileManager.fileExists(
                        atPath: candidateURL.path)
                    let identityBeforeOpenHook = existedBeforeOpenHook
                        ? fileIdentity(at: candidateURL) : nil
                    let checkpointedOffsetBeforeOpenHook =
                        processedBytes[candidateURL.lastPathComponent]
                    let priorHandle = checkpointedOffsetBeforeOpenHook != nil
                        ? openLogFileForReading(at: candidateURL) : nil
                    beforeDataFileOpen?(candidateURL)
                    let opened = try openLogFile(at: candidateURL)
                    if let identity = opened.createdIdentity {
                        processCreatedFileIdentities[
                            candidateURL.lastPathComponent] = identity
                    }
                    let candidateHandle = opened.handle
                    try candidateHandle.seekToEnd()
                    let candidateExpectedOffset = Int(
                        candidateHandle.offsetInFile)
                    let candidateWasReplaced = existedBeforeOpenHook
                        && identityBeforeOpenHook != nil
                        && opened.identity != nil
                        && identityBeforeOpenHook != opened.identity
                    let candidateIdentityUntrusted = existedBeforeOpenHook
                        && (identityBeforeOpenHook == nil
                            || opened.identity == nil)
                    let preservedReplacementOffset = candidateWasReplaced
                        ? checkpointedOffsetBeforeOpenHook.flatMap { offset in
                            replacementPreservesCheckpointedPrefix(
                                priorHandle: priorHandle, newURL: candidateURL,
                                priorIdentity: identityBeforeOpenHook,
                                openedIdentity: opened.identity,
                                byteCount: offset) ? offset : nil
                        } : nil
                    try? priorHandle?.close()
                    let ambiguousReplacement = candidateIdentityUntrusted
                        || (candidateWasReplaced
                            && preservedReplacementOffset == nil)
                    if ambiguousReplacement {
                        legacyUnresolvedSegments.insert(
                            candidateURL.lastPathComponent)
                    }
                    let candidateReplayOffset = min(
                        preservedReplacementOffset
                            ?? (ambiguousReplacement
                                ? candidateExpectedOffset
                            : processedBytes[candidateURL.lastPathComponent]
                                ?? (existedBeforeOpenHook
                                    ? candidateExpectedOffset : 0)),
                        candidateExpectedOffset)
                    if ambiguousReplacement {
                        processedBytes[
                            candidateURL.lastPathComponent] =
                                candidateExpectedOffset
                        checkpointReplacementIdentityIfNeeded(for: candidateURL)
                        guard persistCheckpoint() else {
                            try? candidateHandle.close()
                            return
                        }
                    }
                    if shouldInvokeAppendHook {
                        beforeDataFileAppend?(candidateURL)
                        shouldInvokeAppendHook = false
                    }
                    try candidateHandle.seekToEnd()
                    let observedOffset = Int(candidateHandle.offsetInFile)
                    guard observedOffset + data.count > maximumFileBytes else {
                        selectedURL = candidateURL
                        selectedHandle = candidateHandle
                        expectedOffset = candidateExpectedOffset
                        replayOffset = candidateReplayOffset
                        break
                    }

                    if observedOffset > candidateReplayOffset {
                        if let replay = scanEvents(
                            in: candidateURL, from: candidateReplayOffset,
                            through: observedOffset) {
                            replay.events.forEach(applyToAggregate)
                            if replay.hasDamage {
                                legacyUnresolvedSegments.insert(
                                    candidateURL.lastPathComponent)
                            }
                        } else {
                            legacyUnresolvedSegments.insert(
                                candidateURL.lastPathComponent)
                        }
                        processedBytes[
                            candidateURL.lastPathComponent] = observedOffset
                    }
                    checkpointReplacementIdentityIfNeeded(for: candidateURL)
                    guard persistCheckpoint() else {
                        try? candidateHandle.close()
                        return
                    }
                    try candidateHandle.close()
                }
                guard let url = selectedURL, let handle = selectedHandle else {
                    if enforceRetention() { persistCheckpoint() }
                    return
                }
                defer { try? handle.close() }
                try handle.write(contentsOf: data)
                let finalOffset = Int(handle.offsetInFile)
                if replayOffset < expectedOffset
                    || finalOffset > expectedOffset + data.count {
                    if let replay = scanEvents(
                        in: url, from: replayOffset, through: finalOffset) {
                        replay.events.forEach(applyToAggregate)
                        if replay.events.last != storedEvent {
                            applyToAggregate(storedEvent)
                            legacyUnresolvedSegments.insert(
                                url.lastPathComponent)
                        }
                        if replay.hasDamage {
                            legacyUnresolvedSegments.insert(
                                url.lastPathComponent)
                        }
                    } else {
                        applyToAggregate(storedEvent)
                        legacyUnresolvedSegments.insert(
                            url.lastPathComponent)
                    }
                } else {
                    applyToAggregate(storedEvent)
                }
                processedBytes[url.lastPathComponent] = finalOffset
                checkpointReplacementIdentityIfNeeded(for: url)
                guard persistCheckpoint() else { return }
                if enforceRetention() { persistCheckpoint() }
            }
        } catch {
            // Diagnostics must never break or leak into the user's conversation.
        }
    }

    private func loadAggregateIfNeeded() {
        try? withDirectoryLock { refreshAggregateLocked() }
    }

    private func refreshAggregateLocked() {
        aggregateLoaded = false
        recoveryCheckpointReady = false
        aggregateEventCount = 0
        aggregateMessageCount = 0
        aggregateToolCallCount = 0
        aggregateFailedToolCallCount = 0
        aggregateSignalCounts = [:]
        aggregateToolFailureCounts = [:]
        processedBytes = [:]
        legacyUnresolvedSegments = []
        legacyDiscardedBaselineCount = 0
        legacyDiscardedSegmentIDs = []
        legacyCheckpointedReplacementIdentities = [:]
        loadedBareLegacySummary = false
        loadAggregateFromDiskLocked()
    }

    private func loadAggregateFromDiskLocked() {
        guard !aggregateLoaded else { return }
        aggregateLoaded = true
        isInitialRecovery = !hasCompletedInitialRecovery
        defer { isInitialRecovery = false }
        if let data = try? Data(contentsOf: summaryURL),
           let checkpoint = try? JSONDecoder().decode(
            ConversationQualityCheckpoint.self, from: data) {
            setAggregate(checkpoint.summary)
            processedBytes = checkpoint.processedBytes
            legacyUnresolvedSegments = Set(
                checkpoint.legacyUnresolvedSegments ?? [])
            legacyDiscardedBaselineCount =
                checkpoint.legacyDiscardedSegmentCount ?? 0
            legacyDiscardedSegmentIDs = Set(
                checkpoint.legacyDiscardedSegmentIDs ?? [])
            legacyCheckpointedReplacementIdentities =
                checkpoint.legacyCheckpointedReplacementIdentities ?? [:]
        } else if let data = try? Data(contentsOf: summaryURL),
                  let legacy = try? JSONDecoder().decode(
                    ConversationQualitySummary.self, from: data) {
            loadedBareLegacySummary = true
            setAggregate(legacy)
            processedBytes = currentLogFileSizes()
            replayLegacyModifiedSegments(after: summaryModificationDate)
        }
        reconcileDiscardMarkers()
        replayUncheckpointedEvents()
        guard persistCheckpoint() else { return }
        if enforceRetention(), !persistCheckpoint() { return }
        recoveryCheckpointReady = true
        hasCompletedInitialRecovery = true
    }

    private func withDirectoryLock<T>(_ body: () throws -> T) throws -> T {
        try fileManager.createDirectory(
            at: directoryURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let lockURL = directoryURL.appendingPathComponent(".quality.lock")
        let descriptor = Darwin.open(
            lockURL.path,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        while lockOperation(descriptor, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else {
                _ = closeOperation(descriptor)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        defer {
            while lockOperation(descriptor, LOCK_UN) != 0, errno == EINTR {}
            _ = closeOperation(descriptor)
        }
        return try body()
    }

    private func replayUncheckpointedEvents() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = sortedLogFiles((try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: nil)) ?? [])
        for url in files {
            guard let data = try? Data(contentsOf: url) else { continue }
            let name = url.lastPathComponent
            let offset = min(max(0, processedBytes[name] ?? 0), data.count)
            guard offset < data.count else { continue }
            let suffix = data.subdata(in: offset..<data.count)
            let scan = scanCompleteRecords(suffix, decoder: decoder)
            scan.events.forEach(applyToAggregate)
            if scan.hasDamage {
                legacyUnresolvedSegments.insert(name)
            }
            processedBytes[name] = data.count
        }
    }

    private func recentMessagesLocked(
        surface: String, limit: Int, maximumBytes: Int
    ) -> [ConversationQualityEvent] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = sortedLogFiles((try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: nil)) ?? [])
        var newestFirst: [ConversationQualityEvent] = []
        var remainingBytes = maximumBytes
        for url in files.reversed() {
            guard newestFirst.count < limit,
                  let data = try? readData(url) else { continue }
            let events = scanCompleteRecords(data, decoder: decoder).events
            for event in events.reversed() where newestFirst.count < limit {
                guard event.surface == surface,
                      event.kind == "message",
                      let role = event.role,
                      let text = event.text,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      remainingBytes > 0 else { continue }
                let bounded = Self.boundedUTF8(
                    text, limit: min(4_096, remainingBytes))
                guard !bounded.isEmpty else { continue }
                newestFirst.append(ConversationQualityEvent(
                    timestamp: event.timestamp,
                    conversationID: event.conversationID,
                    surface: event.surface,
                    kind: event.kind,
                    role: role,
                    text: bounded,
                    tool: nil,
                    toolPhase: nil,
                    toolSucceeded: nil,
                    toolErrorCode: nil,
                    argumentKeys: nil,
                    signals: event.signals))
                remainingBytes -= bounded.utf8.count
            }
        }
        return newestFirst.reversed()
    }

    private func scanEvents(
        in url: URL, from offset: Int, through end: Int
    ) -> ConversationQualityRecordScan? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? readData(url) else { return nil }
        let lower = min(max(0, offset), data.count)
        let upper = min(max(lower, end), data.count)
        guard lower < upper, upper == end else { return nil }
        return scanCompleteRecords(
            data.subdata(in: lower..<upper), decoder: decoder)
    }

    private func scanCompleteRecords(
        _ data: Data, decoder: JSONDecoder
    ) -> ConversationQualityRecordScan {
        var events: [ConversationQualityEvent] = []
        var hasDamage = false
        var lineStart = data.startIndex
        while let newline = data[lineStart...].firstIndex(of: 0x0A) {
            let line = data[lineStart..<newline]
            if line.isEmpty {
                lineStart = data.index(after: newline)
                continue
            }
            if let event = try? decoder.decode(
                ConversationQualityEvent.self, from: Data(line)) {
                events.append(event)
            } else {
                hasDamage = true
            }
            lineStart = data.index(after: newline)
        }
        if lineStart != data.endIndex { hasDamage = true }
        return ConversationQualityRecordScan(
            events: events, hasDamage: hasDamage)
    }

    private func logURL(for date: Date, anticipatedBytes: Int) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let prefix = formatter.string(from: date)
        let existing = sortedLogFiles((try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
        if let latest = existing.last {
            let size = (try? latest.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size + anticipatedBytes <= maximumFileBytes { return latest }
        }
        let nextIndex = existing.compactMap(rotationIndex).max().map { $0 + 1 } ?? 0
        let suffix = nextIndex == 0 ? "" : "-\(nextIndex)"
        return directoryURL.appendingPathComponent(prefix + suffix + ".jsonl")
    }

    private var summaryURL: URL {
        directoryURL.appendingPathComponent("quality-summary.json")
    }

    private var summaryModificationDate: Date {
        (try? summaryURL.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantFuture
    }

    private func currentLogFileSizes() -> [String: Int] {
        let files = (try? fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return Dictionary(uniqueKeysWithValues: files.compactMap { url in
            guard url.pathExtension == "jsonl" else { return nil }
            let size = (try? url.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (url.lastPathComponent, size)
        })
    }

    /// A bare legacy summary has no byte offsets, so an existing segment's
    /// summarized prefix and crash tail cannot be separated without guessing.
    /// Preserve and report that segment as unresolved instead of corrupting the
    /// aggregate. A segment created after the summary is wholly new and safe to
    /// replay. The checkpoint written afterward makes later recovery exact.
    private func replayLegacyModifiedSegments(after checkpointDate: Date) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = sortedLogFiles((try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [
                .creationDateKey, .contentModificationDateKey,
            ])) ?? [])
        for url in files {
            let values = try? url.resourceValues(forKeys: [
                .creationDateKey, .contentModificationDateKey,
            ])
            let modified = values?.contentModificationDate ?? .distantPast
            guard modified >= checkpointDate else { continue }
            let createdAfterCheckpoint = values?.creationDate.map {
                $0 > checkpointDate
            } ?? false
            guard let data = try? readData(url) else {
                legacyUnresolvedSegments.insert(url.lastPathComponent)
                continue
            }
            let lines = data.split(separator: 0x0A)
            let events = lines.compactMap {
                try? decoder.decode(ConversationQualityEvent.self, from: Data($0))
            }
            if events.count != lines.count {
                legacyUnresolvedSegments.insert(url.lastPathComponent)
            } else if createdAfterCheckpoint {
                for event in events { applyToAggregate(event) }
            } else {
                legacyUnresolvedSegments.insert(url.lastPathComponent)
            }
        }
    }

    private func compactStorageEvent(
        from event: ConversationQualityEvent
    ) -> ConversationQualityEvent {
        ConversationQualityEvent(
            timestamp: event.timestamp,
            conversationID: "truncated",
            surface: "diagnostic",
            kind: event.kind,
            role: event.role.map { _ in "truncated" },
            text: event.text.map { _ in "[truncated for local diagnostic retention]" },
            tool: event.tool.map(Self.canonicalToolName),
            toolPhase: event.toolPhase,
            toolSucceeded: event.toolSucceeded,
            toolErrorCode: event.toolErrorCode.map { _ in "metadata_truncated" },
            argumentKeys: event.argumentKeys.map { _ in [] },
            signals: event.signals)
    }

    private func applyToAggregate(_ event: ConversationQualityEvent) {
        guard !(event.kind == "tool" && event.toolPhase == "start") else { return }
        aggregateEventCount += 1
        if event.kind == "message" { aggregateMessageCount += 1 }
        if event.kind == "tool" {
            aggregateToolCallCount += 1
            if event.toolSucceeded == false {
                aggregateFailedToolCallCount += 1
                if let tool = event.tool {
                    aggregateToolFailureCounts[
                        Self.canonicalToolName(tool), default: 0] += 1
                }
            }
        }
        for signal in event.signals {
            aggregateSignalCounts[signal, default: 0] += 1
        }
    }

    private func setAggregate(_ summary: ConversationQualitySummary) {
        aggregateEventCount = summary.eventCount
        aggregateMessageCount = summary.messageCount
        aggregateToolCallCount = summary.toolCallCount
        aggregateFailedToolCallCount = summary.failedToolCallCount
        let allowedSignals = Set([
            "confusion", "capability_gap", "permission_block",
            "incorrect_capability_denial", "success_claim_disputed", "tool_failure",
        ])
        aggregateSignalCounts = summary.signalCounts.reduce(into: [:]) { result, entry in
            guard allowedSignals.contains(entry.key) else { return }
            result[entry.key, default: 0] += entry.value
        }
        aggregateToolFailureCounts = summary.toolFailureCounts.reduce(into: [:]) {
            result, entry in
            result[Self.canonicalToolName(entry.key), default: 0] += entry.value
        }
    }

    private func aggregateSummary() -> ConversationQualitySummary {
        ConversationQualitySummary(
            eventCount: aggregateEventCount,
            messageCount: aggregateMessageCount,
            toolCallCount: aggregateToolCallCount,
            failedToolCallCount: aggregateFailedToolCallCount,
            signalCounts: aggregateSignalCounts,
            toolFailureCounts: aggregateToolFailureCounts)
    }

    private func aggregateSnapshot() -> ConversationQualitySnapshot {
        ConversationQualitySnapshot(
            summary: aggregateSummary(),
            legacyUnresolvedSegmentCount: legacyUnresolvedSegments.count,
            legacyDiscardedSegmentCount: legacyDiscardedBaselineCount
                + legacyDiscardedSegmentIDs.count)
    }

    @discardableResult
    private func persistCheckpoint() -> Bool {
        do {
            let data = try JSONEncoder().encode(ConversationQualityCheckpoint(
                summary: aggregateSummary(), processedBytes: processedBytes,
                legacyUnresolvedSegments: legacyUnresolvedSegments.sorted(),
                legacyDiscardedSegmentCount: legacyDiscardedBaselineCount,
                legacyDiscardedSegmentIDs:
                    legacyDiscardedSegmentIDs.sorted(),
                legacyCheckpointedReplacementIdentities:
                    legacyCheckpointedReplacementIdentities))
            try persistData(data, summaryURL)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: summaryURL.path)

            let markerIDsStillOnDisk = cleanupCompletedDiscardMarkers()
            let compactableIDs = legacyDiscardedSegmentIDs.subtracting(
                markerIDsStillOnDisk)
            guard !compactableIDs.isEmpty else { return true }
            legacyDiscardedBaselineCount += compactableIDs.count
            legacyDiscardedSegmentIDs.subtract(compactableIDs)
            let compacted = try JSONEncoder().encode(ConversationQualityCheckpoint(
                summary: aggregateSummary(), processedBytes: processedBytes,
                legacyUnresolvedSegments: legacyUnresolvedSegments.sorted(),
                legacyDiscardedSegmentCount: legacyDiscardedBaselineCount,
                legacyDiscardedSegmentIDs:
                    legacyDiscardedSegmentIDs.sorted(),
                legacyCheckpointedReplacementIdentities:
                    legacyCheckpointedReplacementIdentities))
            try persistData(compacted, summaryURL)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: summaryURL.path)
            return true
        } catch {
            // The raw event remains the source of truth if its summary fails.
            return false
        }
    }

    private var discardMarkerDirectoryURL: URL {
        directoryURL.appendingPathComponent(
            "LegacyDiscardMarkers", isDirectory: true)
    }

    private func createDiscardMarker(
        for url: URL
    ) throws -> (id: String, marker: URL, evidence: URL) {
        try fileManager.createDirectory(
            at: discardMarkerDirectoryURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let id = UUID().uuidString.lowercased()
        let marker = discardMarkerDirectoryURL
            .appendingPathComponent(id + ".marker")
        let evidence = discardMarkerDirectoryURL
            .appendingPathComponent(id + ".evidence")
        let markerData = try JSONEncoder().encode(
            ConversationQualityDiscardMarker(
                originalName: url.lastPathComponent, phase: "prepared"))
        try markerData.write(to: marker, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: marker.path)
        return (id, marker, evidence)
    }

    private func discardLegacyEvidence(at url: URL) -> String? {
        guard !hasPreparedDiscardMarker(for: url.lastPathComponent) else {
            return nil
        }
        guard let discard = try? createDiscardMarker(for: url) else { return nil }
        do {
            try moveData(url, discard.evidence)
            processCreatedFileIdentities.removeValue(
                forKey: url.lastPathComponent)
        } catch {
            try? removeMarkerData(discard.marker)
            return nil
        }
        do {
            let markerData = try JSONEncoder().encode(
                ConversationQualityDiscardMarker(
                    originalName: url.lastPathComponent,
                    phase: "quarantined"))
            try markerData.write(to: discard.marker, options: .atomic)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: discard.marker.path)
            try removeData(discard.evidence)
            return discard.id
        } catch {
            return nil
        }
    }

    private func hasPreparedDiscardMarker(for originalName: String) -> Bool {
        let markers = (try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "marker"
            } ?? []
        return markers.contains { marker in
            guard let data = try? Data(contentsOf: marker) else { return false }
            if let decoded = try? JSONDecoder().decode(
                ConversationQualityDiscardMarker.self, from: data) {
                return decoded.originalName == originalName
                    && decoded.phase != "quarantined"
            }
            return String(data: data, encoding: .utf8) == originalName
        }
    }

    private func hasQuarantinedEvidence(for originalName: String) -> Bool {
        let markers = (try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "marker"
            } ?? []
        return markers.contains { marker in
            guard let data = try? Data(contentsOf: marker),
                  let decoded = try? JSONDecoder().decode(
                    ConversationQualityDiscardMarker.self, from: data),
                  decoded.originalName == originalName,
                  decoded.phase == "quarantined" else { return false }
            let evidence = discardMarkerDirectoryURL.appendingPathComponent(
                marker.deletingPathExtension().lastPathComponent + ".evidence")
            return fileManager.fileExists(atPath: evidence.path)
        }
    }

    private func checkpointReplacementIdentityIfNeeded(for url: URL) {
        let name = url.lastPathComponent
        guard let identity = processCreatedFileIdentities[name],
              hasQuarantinedEvidence(for: name) else { return }
        legacyCheckpointedReplacementIdentities[name] = identity
    }

    private func reconcileDiscardMarkers() {
        let markers = (try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "marker"
            }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        var completedLegacyMarkers: [(id: String, name: String)] = []
        for marker in markers {
            let id = marker.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: marker) else { continue }
            let decoded = try? JSONDecoder().decode(
                ConversationQualityDiscardMarker.self, from: data)
            let legacyName = decoded == nil
                ? String(data: data, encoding: .utf8) : nil
            guard let name = decoded?.originalName ?? legacyName,
                  !name.isEmpty else { continue }

            if let decoded {
                let evidence = discardMarkerDirectoryURL
                    .appendingPathComponent(id + ".evidence")
                let original = directoryURL.appendingPathComponent(name)
                let evidenceExists = fileManager.fileExists(atPath: evidence.path)
                let originalExists = fileManager.fileExists(atPath: original.path)
                let preparedWithoutMove = decoded.phase != "quarantined"
                    && !evidenceExists && originalExists
                if preparedWithoutMove {
                    try? removeMarkerData(marker)
                    continue
                }
                if evidenceExists {
                    do {
                        try removeData(evidence)
                    } catch {
                        continue
                    }
                }
                let alreadyCheckpointed = legacyDiscardedSegmentIDs.contains(id)
                legacyDiscardedSegmentIDs.insert(id)
                if alreadyCheckpointed {
                    if originalExists, processedBytes[name] == nil {
                        reconcileReplacementMetadata(name: name, url: original)
                    }
                    continue
                }
            } else {
                let original = directoryURL.appendingPathComponent(name)
                guard !fileManager.fileExists(atPath: original.path) else {
                    try? removeMarkerData(marker)
                    continue
                }
                completedLegacyMarkers.append((id, name))
                continue
            }

            let original = directoryURL.appendingPathComponent(name)
            if fileManager.fileExists(atPath: original.path) {
                reconcileReplacementMetadata(name: name, url: original)
            } else {
                legacyUnresolvedSegments.remove(name)
                processedBytes.removeValue(forKey: name)
                legacyCheckpointedReplacementIdentities.removeValue(forKey: name)
            }
        }

        let unidentifiedLegacyMarkers = completedLegacyMarkers.filter({
            !legacyDiscardedSegmentIDs.contains($0.id)
        })
        let baselineCoverage = min(
            legacyDiscardedBaselineCount, unidentifiedLegacyMarkers.count)
        for entry in unidentifiedLegacyMarkers.dropFirst(baselineCoverage) {
            legacyDiscardedSegmentIDs.insert(entry.id)
            legacyUnresolvedSegments.remove(entry.name)
            processedBytes.removeValue(forKey: entry.name)
            legacyCheckpointedReplacementIdentities.removeValue(
                forKey: entry.name)
        }
    }

    private func reconcileReplacementMetadata(name: String, url: URL) {
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]).fileSize) ?? 0
        if let checkpointedIdentity =
            legacyCheckpointedReplacementIdentities[name] {
            defer {
                legacyCheckpointedReplacementIdentities.removeValue(
                    forKey: name)
            }
            guard fileIdentity(at: url) == checkpointedIdentity,
                  let checkpointedOffset = processedBytes[name] else {
                legacyUnresolvedSegments.insert(name)
                processedBytes[name] = size
                return
            }
            guard size >= checkpointedOffset else {
                legacyUnresolvedSegments.insert(name)
                processedBytes[name] = size
                return
            }
            guard let suffix = replacementSuffixScan(
                at: url, from: checkpointedOffset, through: size) else {
                legacyUnresolvedSegments.insert(name)
                processedBytes[name] = size
                return
            }
            suffix.events.forEach(applyToAggregate)
            processedBytes[name] = size
            if !suffix.hasDamage {
                legacyUnresolvedSegments.remove(name)
            } else {
                legacyUnresolvedSegments.insert(name)
            }
            return
        }
        if !isInitialRecovery {
            if let currentIdentity = fileIdentity(at: url),
               let createdIdentity = processCreatedFileIdentities[name],
               processedBytes[name] == size,
               createdIdentity == currentIdentity {
                legacyUnresolvedSegments.remove(name)
            } else {
                legacyUnresolvedSegments.insert(name)
                processedBytes[name] = size
            }
            return
        }
        guard !loadedBareLegacySummary else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? readData(url) else {
            legacyUnresolvedSegments.insert(name)
            processedBytes[name] = size
            return
        }
        let lines = data.split(separator: 0x0A)
        let fullyDecodable = !lines.isEmpty && lines.allSatisfy {
            (try? decoder.decode(
                ConversationQualityEvent.self, from: Data($0))) != nil
        }
        if fullyDecodable {
            legacyUnresolvedSegments.remove(name)
            processedBytes[name] = 0
        } else {
            legacyUnresolvedSegments.insert(name)
            processedBytes[name] = size
        }
    }

    private func replacementSuffixScan(
        at url: URL, from offset: Int, through end: Int
    ) -> ConversationQualityRecordScan? {
        guard offset < end else {
            return ConversationQualityRecordScan(events: [], hasDamage: false)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? readData(url) else { return nil }
        let lower = min(max(0, offset), data.count)
        let upper = min(max(lower, end), data.count)
        guard upper == end else { return nil }
        return scanCompleteRecords(
            data.subdata(in: lower..<upper), decoder: decoder)
    }

    private func cleanupCompletedDiscardMarkers() -> Set<String> {
        let markers = (try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: nil))?.filter {
                $0.pathExtension == "marker"
            } ?? []
        var remaining = Set<String>()
        for marker in markers {
            let id = marker.deletingPathExtension().lastPathComponent
            guard let markerData = try? Data(contentsOf: marker) else {
                remaining.insert(id)
                continue
            }
            let decoded = try? JSONDecoder().decode(
                ConversationQualityDiscardMarker.self, from: markerData)
            let legacyName = decoded == nil
                ? String(data: markerData, encoding: .utf8) : nil
            guard let name = decoded?.originalName ?? legacyName,
                  !name.isEmpty else {
                remaining.insert(id)
                continue
            }
            let evidence = discardMarkerDirectoryURL
                .appendingPathComponent(id + ".evidence")
            guard !fileManager.fileExists(atPath: evidence.path) else {
                remaining.insert(id)
                continue
            }
            do {
                try removeMarkerData(marker)
            } catch {
                remaining.insert(id)
            }
        }
        if (try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: nil).isEmpty) == true {
            try? fileManager.removeItem(at: discardMarkerDirectoryURL)
        }
        return remaining
    }

    @discardableResult
    private func enforceRetention() -> Bool {
        let priorProcessedBytes = processedBytes
        let priorUnresolvedSegments = legacyUnresolvedSegments
        let priorDiscardedBaselineCount = legacyDiscardedBaselineCount
        let priorDiscardedSegmentIDs = legacyDiscardedSegmentIDs
        let priorReplacementIdentities =
            legacyCheckpointedReplacementIdentities
        reconcileDiscardMarkers()
        let pendingEvidenceBytes = ((try? fileManager.contentsOfDirectory(
            at: discardMarkerDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey])) ?? []).reduce(0) {
                result, url in
                guard url.pathExtension == "evidence" else { return result }
                let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0
                return result + size
            }
        var files = sortedLogFiles((try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey])) ?? [])
        var sizes = files.map {
            (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        var total = sizes.reduce(0, +) + pendingEvidenceBytes
        let unresolvedBudget = max(1, maximumTotalBytes / 4)
        var unresolvedTotal = pendingEvidenceBytes + zip(files, sizes).reduce(0) {
            result, entry in
            legacyUnresolvedSegments.contains(entry.0.lastPathComponent)
                && legacyCheckpointedReplacementIdentities[
                    entry.0.lastPathComponent] == nil
                ? result + entry.1 : result
        }
        while unresolvedTotal > unresolvedBudget,
              let expiredIndex = files.firstIndex(where: {
                legacyUnresolvedSegments.contains($0.lastPathComponent)
                    && legacyCheckpointedReplacementIdentities[
                        $0.lastPathComponent] == nil
              }) {
            let expired = files[expiredIndex]
            guard let discardID = discardLegacyEvidence(at: expired) else { break }
            let expiredSize = sizes.remove(at: expiredIndex)
            files.remove(at: expiredIndex)
            total -= expiredSize
            unresolvedTotal -= expiredSize
            processedBytes.removeValue(forKey: expired.lastPathComponent)
            legacyUnresolvedSegments.remove(expired.lastPathComponent)
            legacyDiscardedSegmentIDs.insert(discardID)
        }
        while files.count > 1, total > maximumTotalBytes {
            guard let expiredIndex = files.firstIndex(where: {
                !legacyUnresolvedSegments.contains($0.lastPathComponent)
            }) else { break }
            let expired = files[expiredIndex]
            do {
                try removeData(expired)
            } catch {
                break
            }
            total -= sizes.remove(at: expiredIndex)
            files.remove(at: expiredIndex)
            processedBytes.removeValue(forKey: expired.lastPathComponent)
            processCreatedFileIdentities.removeValue(
                forKey: expired.lastPathComponent)
            legacyCheckpointedReplacementIdentities.removeValue(
                forKey: expired.lastPathComponent)
        }
        return processedBytes != priorProcessedBytes
            || legacyUnresolvedSegments != priorUnresolvedSegments
            || legacyDiscardedBaselineCount != priorDiscardedBaselineCount
            || legacyDiscardedSegmentIDs != priorDiscardedSegmentIDs
            || legacyCheckpointedReplacementIdentities
                != priorReplacementIdentities
    }

    private func fileIdentity(at url: URL) -> String? {
        if let readFileIdentity { return readFileIdentity(url) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return fileIdentity(from: info)
    }

    private func openLogFile(
        at url: URL
    ) throws -> (
        handle: FileHandle, createdIdentity: String?, identity: String?
    ) {
        let flags = O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        var descriptor = Darwin.open(
            url.path, flags | O_CREAT | O_EXCL, mode_t(0o600))
        let created = descriptor >= 0
        if descriptor < 0, errno == EEXIST {
            descriptor = Darwin.open(url.path, flags)
        }
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(
            fileDescriptor: descriptor, closeOnDealloc: true)
        let identity = fileIdentity(fileDescriptor: descriptor)
        return (
            handle,
            created ? identity : nil,
            identity)
    }

    private func openLogFileForReading(at url: URL) -> FileHandle? {
        let descriptor = Darwin.open(
            url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func replacementPreservesCheckpointedPrefix(
        priorHandle: FileHandle?, newURL: URL,
        priorIdentity: String?, openedIdentity: String?, byteCount: Int
    ) -> Bool {
        guard byteCount >= 0, let priorHandle, let priorIdentity,
              let openedIdentity,
              fileIdentity(fileDescriptor: priorHandle.fileDescriptor)
                == priorIdentity,
              fileIdentity(at: newURL) == openedIdentity else { return false }
        do {
            try priorHandle.seek(toOffset: 0)
            let priorData = try priorHandle.read(upToCount: byteCount) ?? Data()
            guard priorData.count == byteCount else { return false }
            let replacementData = try readData(newURL)
            guard replacementData.count >= byteCount,
                  fileIdentity(at: newURL) == openedIdentity else { return false }
            return replacementData.prefix(byteCount) == priorData
        } catch {
            return false
        }
    }

    private func fileIdentity(fileDescriptor: Int32) -> String? {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else { return nil }
        return fileIdentity(from: info)
    }

    private func fileIdentity(from info: stat) -> String {
        "\(UInt64(info.st_dev)):\(UInt64(info.st_ino))"
    }

    private func sortedLogFiles(_ urls: [URL]) -> [URL] {
        urls.filter { $0.pathExtension == "jsonl" }.sorted {
            rotationKey($0) < rotationKey($1)
        }
    }

    private func rotationKey(_ url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let date = String(stem.prefix(10))
        let suffix = rotationIndex(url) ?? 0
        return date + String(format: "-%08d", suffix)
    }

    private func rotationIndex(_ url: URL) -> Int? {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.count > 11 ? Int(stem.dropFirst(11)) : 0
    }

    private func evictInactiveConversationAnalysis() {
        while previousAssistantText.count > 128,
              let oldest = conversationRecency.min(by: { $0.value < $1.value })?.key {
            previousAssistantText.removeValue(forKey: oldest)
            conversationRecency.removeValue(forKey: oldest)
        }
    }

    private static func canonicalToolName(_ value: String) -> String {
        VoiceToolCatalog.names.contains(value) ? value : "unknown_tool"
    }

    private static func boundedUTF8(_ value: String, limit: Int) -> String {
        let utf8 = value.utf8
        guard utf8.count > limit else { return value }
        let marker = "\n[truncated for local diagnostic retention]"
        let markerBytes = Array(marker.utf8)
        let prefixLimit = max(0, limit - markerBytes.count)
        let bytes = Array(utf8.prefix(prefixLimit))
        var end = bytes.count
        while end > 0, String(bytes: bytes[..<end], encoding: .utf8) == nil {
            end -= 1
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
            + String(decoding: markerBytes.prefix(limit), as: UTF8.self)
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
        let legacyError = (result as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased().hasPrefix("error:") == true
        let succeeded = object?["ok"] as? Bool ?? !legacyError
        let errorCode = (object?["error"] as? [String: Any])?["code"] as? String
        return (succeeded, errorCode ?? (legacyError ? "tool_rejected" : nil))
    }
}
