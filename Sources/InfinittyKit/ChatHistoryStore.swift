import CryptoKit
import Foundation

/// Durable Chat transcripts. `PetAssistant` keeps threads in memory; without
/// this store a Chat pane always opens empty even though the user already
/// talked in this workspace.
struct ChatHistorySnapshot: Codable, Equatable {
    var activeThreadID: UUID
    var threads: [Thread]

    struct Thread: Codable, Equatable {
        var id: UUID
        var title: String
        var updatedAt: Date
        var messages: [Message]
    }

    struct Message: Codable, Equatable {
        var role: String
        var text: String
        var createdAt: Date
        var author: String?
        var respondingToAuthor: String?
    }
}

struct ChatHistoryStore {
    var directoryURL: URL
    var fileManager: FileManager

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
                .appendingPathComponent("ChatHistory", isDirectory: true)
        }
    }

    func url(forWorkspace workspace: String) -> URL {
        let digest = SHA256.hash(data: Data(workspace.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
        return directoryURL.appendingPathComponent("\(digest).json")
    }

    func load(workspace: String) -> ChatHistorySnapshot? {
        let url = url(forWorkspace: workspace)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ChatHistorySnapshot.self, from: data)
    }

    func save(_ snapshot: ChatHistorySnapshot, workspace: String) throws {
        try fileManager.createDirectory(
            at: directoryURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        let url = url(forWorkspace: workspace)
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension ChatHistorySnapshot {
    static func from(
        threads: [ChatThread], activeThreadID: UUID
    ) -> ChatHistorySnapshot {
        ChatHistorySnapshot(
            activeThreadID: activeThreadID,
            threads: threads.map { thread in
                Thread(
                    id: thread.id,
                    title: thread.title,
                    updatedAt: thread.updatedAt,
                    messages: thread.messages.map {
                        Message(
                            role: $0.role,
                            text: $0.text,
                            createdAt: $0.createdAt,
                            author: $0.author,
                            respondingToAuthor: $0.respondingToAuthor)
                    })
            })
    }
}
