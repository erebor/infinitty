import Foundation

enum VoiceFileOperationsError: LocalizedError, Equatable {
    case emptyPath
    case invalidPath
    case alreadyExists(String)
    case notDirectory(String)
    case outsideWorkspace(String)

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "A file or folder path is required."
        case .invalidPath:
            return "The path contains invalid characters."
        case .alreadyExists(let path):
            return "A file already exists at \(path). Ask to overwrite it explicitly."
        case .notDirectory(let path):
            return "The folder does not exist at \(path)."
        case .outsideWorkspace(let path):
            return "Refusing to write outside the workspace: \(path)"
        }
    }
}

/// Direct file actions used by the voice layer. File creation is deliberately
/// narrow: text data, atomic replacement, and no implicit overwrite.
enum VoiceFileOperations {
    static func resolvedURL(
        path rawPath: String,
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VoiceFileOperationsError.emptyPath }
        guard !trimmed.contains("\0") else { throw VoiceFileOperationsError.invalidPath }

        let expanded: String
        if trimmed == "~" {
            expanded = fileManager.homeDirectoryForCurrentUser.path
        } else if trimmed.hasPrefix("~/") {
            expanded = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(String(trimmed.dropFirst(2))).path
        } else {
            expanded = trimmed
        }

        let url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else {
            let base = baseDirectory ?? fileManager.homeDirectoryForCurrentUser
            url = base.appendingPathComponent(expanded)
        }
        return url.standardizedFileURL
    }

    static func containsForbiddenComponent(_ url: URL) -> Bool {
        let forbidden = [".ssh", "Library/LaunchAgents", "Library/LaunchDaemons"]
        let path = url.path
        return forbidden.contains { path.contains("/\($0)") || path.hasSuffix("/\($0)") }
    }

    static func isInside(_ url: URL, workspaceRoot: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let root = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == root || resolved.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    @discardableResult
    static func createFile(
        path: String,
        content: String,
        baseDirectory: URL? = nil,
        workspaceRoot: URL? = nil,
        overwrite: Bool,
        fileManager: FileManager = .default
    ) throws -> URL {
        let url = try resolvedURL(
            path: path, baseDirectory: baseDirectory, fileManager: fileManager)
        let root = workspaceRoot ?? baseDirectory ?? fileManager.homeDirectoryForCurrentUser
        guard isInside(url, workspaceRoot: root), !containsForbiddenComponent(url) else {
            throw VoiceFileOperationsError.outsideWorkspace(url.path)
        }
        if fileManager.fileExists(atPath: url.path), !overwrite {
            throw VoiceFileOperationsError.alreadyExists(url.path)
        }
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let options: Data.WritingOptions = overwrite ? .atomic : .withoutOverwriting
        do {
            try Data(content.utf8).write(to: url, options: options)
        } catch CocoaError.fileWriteFileExists {
            throw VoiceFileOperationsError.alreadyExists(url.path)
        }
        return url
    }

    static func existingDirectory(
        path: String,
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let url = try resolvedURL(
            path: path, baseDirectory: baseDirectory, fileManager: fileManager)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw VoiceFileOperationsError.notDirectory(url.path)
        }
        return url
    }
}
