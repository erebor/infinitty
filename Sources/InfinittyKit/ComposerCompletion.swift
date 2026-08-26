import Foundation

/// `@` and `/` completion for the Chat composer.
///
/// Both prefixes are already understood by the backing CLI when the text is
/// sent (`claude --input-format stream-json` resolves `@path` references and
/// `/command` invocations itself), so this is a suggestion-and-insertion
/// problem rather than a command engine. Infinitty's own concept — tagging an
/// ensemble agent — rides on `@` alongside files.
enum ComposerCompletion {

    // MARK: Trigger

    enum Prefix: Character, Equatable {
        case at = "@"
        case slash = "/"
    }

    /// A completion token being typed immediately before the caret.
    struct Trigger: Equatable {
        let prefix: Prefix
        /// Text after the prefix, e.g. "Sour" in "@Sour".
        let query: String
        /// Offset of the prefix character itself, in Character units.
        let start: Int
        /// Offset just past the token (the caret).
        let end: Int
    }

    /// Characters allowed inside a token. Paths and skill names need these;
    /// whitespace always ends a token.
    private static let tokenExtras = Set("-_./:")

    /// Find the completion token the caret sits at the end of, if any.
    ///
    /// - `@` fires at the start of the text or after whitespace, so an email
    ///   address or a `foo@bar` fragment mid-word does not open a menu.
    /// - `/` fires only when it is the first character of the message. This is
    ///   deliberate: paths like `src/main.swift` contain slashes constantly,
    ///   and a menu popping open mid-path would be unusable.
    static func trigger(in text: String, caret: Int? = nil) -> Trigger? {
        let characters = Array(text)
        let end = min(max(caret ?? characters.count, 0), characters.count)
        guard end > 0 else { return nil }

        var index = end - 1
        while index >= 0 {
            let character = characters[index]
            if let prefix = Prefix(rawValue: character) {
                let opensHere: Bool
                switch prefix {
                case .slash:
                    opensHere = index == 0
                case .at:
                    opensHere = index == 0 || characters[index - 1].isWhitespace
                }
                if opensHere {
                    // Everything between the prefix and the caret is the query.
                    let query = String(characters[(index + 1)..<end])
                    guard isValidQuery(query) else { return nil }
                    return Trigger(
                        prefix: prefix, query: query, start: index, end: end)
                }
                // Not a trigger in this position. A slash is still an ordinary
                // path separator, so keep walking back through "@a/b/c"; an `@`
                // mid-word (an email address) means there is no token at all.
                if prefix == .at { return nil }
            }
            if character.isWhitespace { return nil }
            if !character.isLetter, !character.isNumber,
               !tokenExtras.contains(character)
            { return nil }
            index -= 1
        }
        return nil
    }

    private static func isValidQuery(_ query: String) -> Bool {
        !query.contains(where: \.isWhitespace)
    }

    /// Replace a trigger's token with the chosen insertion, returning the new
    /// text and where the caret should land.
    static func apply(
        _ suggestion: Suggestion, to text: String, trigger: Trigger
    ) -> (text: String, caret: Int) {
        let characters = Array(text)
        let head = String(characters[0..<trigger.start])
        let tail = String(characters[trigger.end...])
        // A trailing space is what the person would type next anyway, and it
        // also closes the menu — but never double it up.
        let separator = tail.first?.isWhitespace == true ? "" : " "
        let inserted = suggestion.insertion + separator
        return (head + inserted + tail, trigger.start + inserted.count)
    }

    // MARK: Suggestions

    struct Suggestion: Identifiable, Equatable {
        enum Kind: String, Equatable {
            case file
            case agent
            case command
            case skill

            /// SF Symbol shown beside the row.
            var symbol: String {
                switch self {
                case .file: "doc"
                case .agent: "person.crop.circle"
                case .command: "chevron.left.forwardslash.chevron.right"
                case .skill: "sparkles"
                }
            }

            var groupTitle: String {
                switch self {
                case .file: "Files"
                case .agent: "Agents"
                case .command: "Commands"
                case .skill: "Skills"
                }
            }
        }

        let id: String
        let kind: Kind
        /// Display name, e.g. "releasing-infinitty".
        let label: String
        /// Secondary line: a path, alias, or one-line description.
        let detail: String?
        /// Exactly what replaces the token, prefix included.
        let insertion: String
        /// Agents only: a disabled roster member is still listed (so you can
        /// see who is in the chat) but drawn dimmed and marked, because
        /// mentioning it is rejected by `ChatEnsemble.route`.
        let isEnabled: Bool

        init(
            kind: Kind, label: String, detail: String? = nil,
            insertion: String? = nil, isEnabled: Bool = true
        ) {
            self.id = "\(kind.rawValue):\(label)"
            self.kind = kind
            self.label = label
            self.detail = detail
            self.isEnabled = isEnabled
            self.insertion = insertion
                ?? (kind == .file || kind == .agent ? "@\(label)" : "/\(label)")
        }
    }

    /// Rank candidates against a query.
    ///
    /// With 343 skills installed, an unranked list is unusable — so this is a
    /// subsequence match scored to favour prefix hits and hits on word
    /// boundaries, which is what makes "rel-inf" find "releasing-infinitty".
    static func rank(
        _ candidates: [Suggestion], query: String, limit: Int = 12
    ) -> [Suggestion] {
        guard !query.isEmpty else {
            return Array(candidates.prefix(limit))
        }
        let needle = query.lowercased()
        let scored = candidates.compactMap { candidate -> (Suggestion, Int)? in
            guard let score = score(candidate.label.lowercased(), needle)
            else { return nil }
            return (candidate, score)
        }
        return scored
            .sorted {
                $0.1 == $1.1
                    ? $0.0.label.count < $1.0.label.count
                    : $0.1 > $1.1
            }
            .prefix(limit)
            .map(\.0)
    }

    /// Subsequence score, or nil when the needle does not appear in order.
    private static func score(_ haystack: String, _ needle: String) -> Int? {
        if haystack == needle { return 1_000 }
        if haystack.hasPrefix(needle) { return 500 - haystack.count }

        var total = 0
        var streak = 0
        var previousWasBoundary = true
        var haystackIndex = haystack.startIndex
        var matchedIndex = needle.startIndex

        while haystackIndex < haystack.endIndex, matchedIndex < needle.endIndex {
            let character = haystack[haystackIndex]
            if character == needle[matchedIndex] {
                streak += 1
                total += 10 + streak * 2 + (previousWasBoundary ? 15 : 0)
                matchedIndex = needle.index(after: matchedIndex)
            } else {
                streak = 0
            }
            previousWasBoundary = !character.isLetter && !character.isNumber
            haystackIndex = haystack.index(after: haystackIndex)
        }
        guard matchedIndex == needle.endIndex else { return nil }
        // Shorter names that matched the whole needle are the better answer.
        return total - haystack.count
    }
}
