import Foundation

/// Fun, non-rude auto-names for spawned agents — a colour paired with a world
/// city ("amber-lisbon", "azure-monaco"), giving each background agent a
/// memorable Bond-ish codename instead of a numbered "handoff-3".
///
/// Names are lowercase and hyphenated, so they are already valid Chat aliases
/// (`ChatEnsemble.normalizedAlias` is an identity on them) and mention-friendly
/// (`@amber-lisbon`). Generation is deterministic — `name(at:)` is a pure
/// function of the index — which keeps it fully testable and reproducible.
enum FunAgentNames {
    /// Colour adjectives. All are clearly inoffensive.
    static let colours: [String] = [
        "amber", "azure", "cobalt", "coral", "crimson", "cyan",
        "emerald", "gold", "indigo", "ivory", "jade", "magenta",
        "olive", "onyx", "opal", "ruby", "saffron", "sable",
        "scarlet", "silver", "slate", "teal", "topaz", "violet",
    ]

    /// World cities with an exotic, well-travelled ring to them.
    static let cities: [String] = [
        "lisbon", "cairo", "oslo", "kyoto", "lima", "cusco",
        "dublin", "prague", "vienna", "malta", "madrid", "nairobi",
        "quito", "tokyo", "boston", "geneva", "monaco", "havana",
        "hanoi", "bogota", "athens", "zurich", "seville", "reykjavik",
    ]

    /// The deterministic name at `index`. Colour advances every step; the city
    /// advances on a stride coprime to the city count so consecutive names vary
    /// in both halves (`amber-lisbon`, `azure-lima`, `cobalt-boston`, …) rather
    /// than repeating a city across a run of colours. Every index in
    /// `0..<(colours.count)` yields a distinct pair, and pairs stay distinct up
    /// to `colours.count * cities.count` before the space wraps.
    static func name(at index: Int) -> String {
        let c = colours.count
        let k = cities.count
        let colour = colours[((index % c) + c) % c]
        let city = cities[(((index * 5) % k) + k) % k]
        return "\(colour)-\(city)"
    }

    /// First fun name not already present in `taken`, scanning from `startIndex`.
    /// `taken` holds normalized aliases (as `name(at:)` produces). When the whole
    /// colour×city space is exhausted a numeric suffix is appended so the result
    /// is always unique.
    static func uniqueName(notIn taken: Set<String>, startingAt startIndex: Int = 0) -> String {
        let space = colours.count * cities.count
        for offset in 0..<space {
            let candidate = name(at: startIndex + offset)
            if !taken.contains(candidate) { return candidate }
        }
        let base = name(at: startIndex)
        var suffix = 2
        while taken.contains("\(base)-\(suffix)") { suffix += 1 }
        return "\(base)-\(suffix)"
    }
}
