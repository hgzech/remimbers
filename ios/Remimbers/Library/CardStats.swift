import Foundation

/// Mirrors `src/lib/cardStats.ts`.
enum CardStats {
    private static func plural(_ n: Int, _ word: String) -> String {
        "\(n) \(word)\(n == 1 ? "" : "s")"
    }

    /// "now", "in 20 min", "in 5 hours", "in 12 days", "in 3 months".
    static func until(_ due: Date, now: Date) -> String {
        let seconds = due.timeIntervalSince(now)
        if seconds <= 0 { return "now" }
        let minute = 60.0, hour = 3600.0, day = 86_400.0
        if seconds < hour { return "in \(max(1, Int((seconds / minute).rounded()))) min" }
        if seconds < day { return "in \(plural(Int((seconds / hour).rounded()), "hour"))" }
        let days = Int((seconds / day).rounded())
        if days < 45 { return "in \(plural(days, "day"))" }
        let months = Int((Double(days) / 30.44).rounded())
        if months < 18 { return "in \(plural(months, "month"))" }
        return "in \(String(format: "%.1f", Double(days) / 365.25)) years"
    }

    /// "8 reviews · forgot 2× · next in 12 days", or "New · due now".
    static func line(for card: Flashcard, now: Date) -> String {
        let isNew = card.state == 0
        let untilText = until(card.due.dateValue(), now: now)
        var parts: [String] = [isNew ? "New" : plural(card.reps, "review")]
        if card.lapses > 0 { parts.append("forgot \(card.lapses)×") }
        parts.append(untilText == "now" ? "due now" : "next \(untilText)")
        return parts.joined(separator: " · ")
    }

    /// Case- and accent-insensitive search text, matching `searchText`/`normalize`.
    static func searchText(for card: Flashcard) -> String {
        normalize(([card.front, card.back] + card.tags).joined(separator: "\n"))
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }

    static func matches(_ haystack: String, query: String) -> Bool {
        let terms = normalize(query).split(separator: " ").map(String.init).filter { !$0.isEmpty }
        return terms.allSatisfy { haystack.contains($0) }
    }
}
