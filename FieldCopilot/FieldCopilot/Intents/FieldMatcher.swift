import Foundation

/// Finds the record someone means from a few spoken words: "the chiller
/// job", "4822", "contactor", "A 204".
enum FieldMatcher {
    /// The best matches for `query`, best first; empty when nothing fits.
    /// `names` are what a record is called, `details` anything else about it.
    static func best<T>(_ query: String, in items: [T], names: (T) -> [String], details: (T) -> [String]) -> [T] {
        let asked = words(query)
        guard !asked.isEmpty else { return [] }
        let scored = items.map { item -> (item: T, score: Int) in
            let nameWords = names(item).flatMap(words)
            let detailWords = details(item).flatMap(words)
            // "A204" is heard as "A 204" or "a-204": compare without gaps too.
            let codes = names(item).map(squash)
            var score = asked.reduce(0) { total, word in
                if nameWords.contains(where: { same($0, word) }) { return total + 3 }
                return total + (detailWords.contains { same($0, word) } ? 1 : 0)
            }
            if codes.contains(squash(query)) { score += 100 }
            return (item, score)
        }
        guard let top = scored.map(\.score).max(), top > 0 else { return [] }
        return scored.filter { $0.score == top }.map(\.item)
    }

    /// "e 11", "E-11" and "E1" → "E11", "E11", "E01": the form manuals use.
    static func faultCode(_ spoken: String) -> String? {
        let code = spoken.uppercased().filter { $0.isLetter || $0.isNumber }
        guard let letter = code.first, letter.isLetter else { return nil }
        let digits = code.dropFirst()
        guard (1...2).contains(digits.count), digits.allSatisfy(\.isNumber) else { return nil }
        return "\(letter)\(digits.count == 1 ? "0" : "")\(digits)"
    }

    /// Filler people wrap around the name of a thing.
    private static let filler: Set<String> = [
        "the", "a", "an", "my", "our", "this", "that", "job", "jobs", "work", "order", "wo", "ticket", "part", "parts",
        "unit", "asset", "for", "of", "on", "at", "in", "to", "and", "one", "with",
    ]

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !filler.contains($0) }
    }

    private static func squash(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Equal, or one is the start of the other ("filter" / "filters",
    /// "cap" / "capacitor"). Numbers must match exactly.
    private static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.contains(where: \.isLetter), b.contains(where: \.isLetter), min(a.count, b.count) >= 3 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }
}
