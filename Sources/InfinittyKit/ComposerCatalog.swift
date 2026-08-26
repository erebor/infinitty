import Foundation

/// Where `/` and `@` suggestions come from.
///
/// Commands and skills are read off disk the same way the backing CLI finds
/// them, so the menu offers exactly what typing the name will actually invoke.
/// Scanning is cached — this machine has several hundred skills installed and
/// the composer must not touch the filesystem on every keystroke.
@MainActor
final class ComposerCatalog {
    static let shared = ComposerCatalog()

    private struct Cached {
        let entries: [ComposerCompletion.Suggestion]
        let loadedAt: Date
    }

    /// Long enough that typing is never blocked, short enough that a skill
    /// added mid-session shows up without a restart.
    private static let ttl: TimeInterval = 60

    private var commandCache: [String: Cached] = [:]
    private var fileCache: [String: Cached] = [:]

    private init() {}

    // MARK: Commands and skills

    /// Slash candidates: user and project commands, then skills.
    func commandsAndSkills(projectRoot: String?) -> [ComposerCompletion.Suggestion] {
        let key = projectRoot ?? ""
        if let cached = commandCache[key],
           Date().timeIntervalSince(cached.loadedAt) < Self.ttl
        {
            return cached.entries
        }
        var entries: [ComposerCompletion.Suggestion] = []
        var seen = Set<String>()

        func add(_ suggestion: ComposerCompletion.Suggestion) {
            guard seen.insert(suggestion.label).inserted else { return }
            entries.append(suggestion)
        }

        let home = NSHomeDirectory()
        var commandRoots = ["\(home)/.claude/commands"]
        var skillRoots = ["\(home)/.claude/skills"]
        if let projectRoot, !projectRoot.isEmpty {
            // Project definitions win over user ones, matching CLI precedence.
            commandRoots.insert("\(projectRoot)/.claude/commands", at: 0)
            skillRoots.insert("\(projectRoot)/.claude/skills", at: 0)
        }

        for root in commandRoots {
            for name in markdownCommandNames(in: root) {
                add(.init(kind: .command, label: name, detail: "command"))
            }
        }
        for root in skillRoots {
            for (name, summary) in skillNames(in: root) {
                add(.init(kind: .skill, label: name, detail: summary ?? "skill"))
            }
        }

        commandCache[key] = Cached(entries: entries, loadedAt: Date())
        return entries
    }

    /// `foo.md` -> `foo`.
    private func markdownCommandNames(in directory: String) -> [String] {
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: directory) else { return [] }
        return names
            .filter { $0.hasSuffix(".md") && !$0.hasPrefix(".") }
            .map { String($0.dropLast(3)) }
            .sorted()
    }

    /// A skill is a directory holding SKILL.md; its description is the
    /// frontmatter line, which is what makes the menu readable.
    private func skillNames(in directory: String) -> [(String, String?)] {
        let fileManager = FileManager.default
        guard let names = try? fileManager
            .contentsOfDirectory(atPath: directory) else { return [] }
        return names.sorted().compactMap { name in
            guard !name.hasPrefix(".") else { return nil }
            let manifest = "\(directory)/\(name)/SKILL.md"
            guard fileManager.fileExists(atPath: manifest) else { return nil }
            return (name, Self.frontmatterDescription(at: manifest))
        }
    }

    /// Read only the leading frontmatter block; skill bodies can be long.
    static func frontmatterDescription(at path: String) -> String? {
        guard let handle = FileManager.default.contents(atPath: path),
              let head = String(data: handle.prefix(2048), encoding: .utf8)
        else { return nil }
        for line in head.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("description:") else { continue }
            let value = line.dropFirst("description:".count)
                .trimmingCharacters(in: .whitespaces)
            let trimmed = value.trimmingCharacters(
                in: CharacterSet(charactersIn: "\"'"))
            guard !trimmed.isEmpty else { return nil }
            // One line in a menu row; the full text lives in the skill.
            return trimmed.count > 90
                ? String(trimmed.prefix(88)) + "…"
                : trimmed
        }
        return nil
    }

    // MARK: Files

    /// Repo-relative paths for `@` completion, git-aware so build output and
    /// dependencies never drown the list.
    func files(projectRoot: String?) -> [ComposerCompletion.Suggestion] {
        guard let projectRoot, !projectRoot.isEmpty else { return [] }
        if let cached = fileCache[projectRoot],
           Date().timeIntervalSince(cached.loadedAt) < Self.ttl
        {
            return cached.entries
        }
        let paths = Self.trackedFiles(in: projectRoot)
        let entries = paths.map { path -> ComposerCompletion.Suggestion in
            let name = (path as NSString).lastPathComponent
            let parent = (path as NSString).deletingLastPathComponent
            return .init(
                kind: .file,
                label: path,
                detail: parent.isEmpty ? name : parent,
                insertion: "@\(path)")
        }
        fileCache[projectRoot] = Cached(entries: entries, loadedAt: Date())
        return entries
    }

    /// `git ls-files` when the directory is a repo. Falls back to nothing
    /// rather than walking an arbitrarily large tree on the main thread.
    static func trackedFiles(in root: String, limit: Int = 6000) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-C", root, "ls-files", "--cached", "--others",
            "--exclude-standard",
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .prefix(limit)
            .map(String.init)
    }

    /// Drop caches so a newly added skill or file appears immediately.
    func invalidate() {
        commandCache.removeAll()
        fileCache.removeAll()
    }
}
