import Foundation

/// Up/down recall of previously sent prompts, per Chat thread.
///
/// Shell-style semantics, because that is what the muscle memory expects:
/// the first Up stashes whatever is half-typed, walking past the oldest entry
/// stops rather than wrapping, and coming back down restores the stashed draft
/// exactly. Sending or editing the text abandons the walk.
struct ComposerHistory: Equatable {
    /// Newest last, matching the order things were sent.
    private(set) var entries: [String] = []
    /// Index into `entries` while browsing; nil means not browsing.
    private(set) var cursor: Int?
    /// Whatever was typed before the walk began.
    private(set) var draft: String?

    /// Plenty for recall without holding a session's whole transcript.
    static let limit = 200

    init(entries: [String] = []) {
        self.entries = entries
    }

    var isBrowsing: Bool { cursor != nil }

    /// Remember a sent prompt and end any walk in progress.
    mutating func record(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        reset()
        guard !trimmed.isEmpty else { return }
        // Repeating the same prompt should not fill the history with copies.
        if entries.last == trimmed { return }
        entries.append(trimmed)
        if entries.count > Self.limit {
            entries.removeFirst(entries.count - Self.limit)
        }
    }

    /// Step to an older entry. Returns nil when there is nothing older, so the
    /// caller can leave the text untouched rather than clearing it.
    mutating func previous(current: String) -> String? {
        guard !entries.isEmpty else { return nil }
        if cursor == nil {
            draft = current
            cursor = entries.count - 1
            return entries[entries.count - 1]
        }
        guard let index = cursor, index > 0 else { return nil }
        cursor = index - 1
        return entries[index - 1]
    }

    /// Step to a newer entry, ending at the stashed draft.
    mutating func next() -> String? {
        guard let index = cursor else { return nil }
        if index + 1 < entries.count {
            cursor = index + 1
            return entries[index + 1]
        }
        // Past the newest entry: hand back what was being typed.
        let restored = draft ?? ""
        reset()
        return restored
    }

    /// Abandon the walk, keeping the history itself.
    mutating func reset() {
        cursor = nil
        draft = nil
    }
}
