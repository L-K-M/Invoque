import Foundation

/// fzf-style subsequence scorer: pure, deterministic, and cheap enough to run
/// once per item per keystroke.
///
/// `score("saf", candidate: "Safari")` is high (exact prefix, tight run);
/// `score("sfr", candidate: "Safari")` is lower (same letters, gapped);
/// `score("xyz", candidate: "Safari")` is `nil` (not a subsequence).
enum FuzzyMatcher {

    // MARK: Match

    /// A scored match plus its ranking tier.
    struct Match: Equatable {
        /// Ordering tier: an exact prefix of the candidate beats a
        /// contiguous substring elsewhere, which beats a scattered
        /// subsequence. Users read the list top-down, so "starts with what
        /// I typed" outranks cleverer alignments — Raycast/Alfred ranking.
        enum Tier: Int, Comparable {
            case prefix, infix, fuzzy
            static func < (lhs: Tier, rhs: Tier) -> Bool {
                lhs.rawValue < rhs.rawValue
            }
        }
        let tier: Tier
        let score: Int
    }

    // MARK: Scoring weights

    /// Points per matched character: every alignment starts here.
    private static let basePoints = 10
    /// Bonus when the match continues the previous run (`saf` in `Safari`).
    private static let consecutiveBonus = 20
    /// Bonus when the match opens a word: position 0, after a separator, or
    /// on a camelCase hump (`Preferences` in `System Preferences`).
    private static let wordStartBonus = 12
    /// Bonus when the candidate starts with the whole query: usually what
    /// the user meant.
    private static let prefixBonus = 25
    /// Bonus for same letter, same case, so `Safari` beats `safari`.
    private static let caseBonus = 2
    /// Cost per skipped character before the first match or between
    /// matches: gaps hurt, and so does a late start.
    private static let gapPenalty = 2
    /// Length divisor: one point off per four candidate characters, so short
    /// candidates win near-ties (`Mail` beats `Mailmate` for `mail`).
    private static let lengthPenaltyDivisor = 4

    /// Characters that open a new matchable word.
    private static let separators: Set<Character> = [" ", "-", "_", ".", "/", "\\", "(", "[", "{"]

    // MARK: Scoring

    /// Scores `query` against `candidate`, or `nil` when `query` is not a
    /// case-insensitive subsequence of `candidate`. Empty queries match
    /// nothing: `SearchModel` decides what an empty panel shows.
    ///
    /// Scoring table (higher wins):
    ///
    /// | Component | Points |
    /// |---|---|
    /// | Each matched character | +10 |
    /// | Consecutive run (adjacent to the previous match) | +20 |
    /// | Word start (position 0, after a separator, camelCase hump) | +12 |
    /// | Candidate starts with the whole query | +25 |
    /// | Same case on a matched character | +2 |
    /// | Each skipped character (leading or between matches) | -2 |
    /// | Candidate length | -1 per 4 characters |
    ///
    /// Matching is greedy left-to-right in a single pass over the candidate —
    /// a known tradeoff: it can score a scattered early alignment lower than
    /// a tighter run appearing later in the string (fzf refines with a
    /// backward pass; revisit if ranking feels off).
    static func score(_ query: String, candidate: String) -> Int? {
        match(query, candidate: candidate)?.score
    }

    /// The same case folding is used for scoring and for finding a
    /// contiguous title match. Keep accents and the fast ASCII path.
    private static func folded(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        return text.folding(options: .caseInsensitive, locale: nil)
    }

    static func match(_ query: String, candidate: String) -> Match? {
        guard !query.isEmpty, !candidate.isEmpty else { return nil }

        let foldedQuery = folded(query)
        let queryChars = Array(foldedQuery)
        let candidateText = folded(candidate)
        let foldedCandidate = Array(candidateText)
        let rawQuery = Array(query)
        let rawCandidate = Array(candidate)
        // Expansions such as ß to ss break the one-to-one correspondence
        // needed to look up camelCase boundaries and exact case bonuses.
        let shapesMatch = rawCandidate.count == foldedCandidate.count

        var total = 0
        var searchFrom = 0
        var previousMatch: Int?
        var queryIndex = 0

        for wanted in queryChars {
            var found: Int?
            var cursor = searchFrom
            while cursor < foldedCandidate.count {
                if foldedCandidate[cursor] == wanted {
                    found = cursor
                    break
                }
                cursor += 1
            }
            guard let matchAt = found else { return nil }

            total += Self.basePoints
            if previousMatch == matchAt - 1 {
                total += Self.consecutiveBonus
            }
            if Self.isWordStart(matchAt, folded: foldedCandidate, raw: rawCandidate, shapesMatch: shapesMatch) {
                total += Self.wordStartBonus
            }
            if shapesMatch, rawQuery.count == queryChars.count,
               rawQuery[queryIndex] == rawCandidate[matchAt] {
                total += Self.caseBonus
            }
            total -= Self.gapPenalty * (matchAt - searchFrom)

            searchFrom = matchAt + 1
            previousMatch = matchAt
            queryIndex += 1
        }

        // The greedy alignment may skip a later contiguous hit.
        let tier: Match.Tier
        if shapesMatch {
            if foldedCandidate.starts(with: queryChars) {
                tier = .prefix
            } else {
                tier = candidateText.range(of: foldedQuery) == nil ? .fuzzy : .infix
            }
        } else if let range = titleRange(ofFolded: foldedQuery, in: candidate) {
            // Check the original boundaries for expansions such as ß to ss.
            tier = range.lowerBound == candidate.startIndex ? .prefix : .infix
        } else {
            // A single letter cannot be scattered across a word.
            guard queryChars.count > 1 else { return nil }
            tier = .fuzzy
        }
        if tier == .prefix { total += Self.prefixBonus }
        total -= foldedCandidate.count / Self.lengthPenaltyDivisor
        return Match(tier: tier, score: total)
    }

    /// Return indices into the original title for the row highlight.
    static func titleRange(of query: String, in title: String) -> Range<String.Index>? {
        guard !query.isEmpty else { return nil }
        return titleRange(ofFolded: folded(query), in: title)
    }

    private static func titleRange(ofFolded query: String, in title: String) -> Range<String.Index>? {
        title.range(of: query, options: .caseInsensitive)
    }

    static func contains(_ query: String, in candidate: String) -> Bool {
        guard !query.isEmpty else { return false }
        if candidate.utf8.allSatisfy({ $0 < 128 }) {
            return candidate.lowercased().range(of: folded(query)) != nil
        }
        return titleRange(of: query, in: candidate) != nil
    }

    // MARK: Helpers

    /// Whether `index` opens a word: the first character, anything after a
    /// separator, or a camelCase hump (lowercase followed by uppercase).
    private static func isWordStart(_ index: Int, folded: [Character], raw: [Character], shapesMatch: Bool) -> Bool {
        guard index > 0 else { return true }
        if separators.contains(folded[index - 1]) { return true }
        guard shapesMatch else { return false }
        return raw[index - 1].isLowercase && raw[index].isUppercase
    }
}
