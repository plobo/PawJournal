import Foundation

/// Picks the four types on the Timeline's quick-add bar (spec §4.3).
///
/// "Most-used" is resolved per dog from recent history rather than fixed globally: a senior on
/// daily meds should get a Medication chip, and a puppy shouldn't. It reads the `TimelineEntryRef`
/// projection the view model has already built, so it costs no extra fetch and never touches a
/// `@Model` object.
enum QuickAdd {
    static let slots = 4

    /// Shown until there's enough history to rank — and used to pad a short ranking, so the bar
    /// is always exactly four chips and never reflows as history accumulates.
    static let defaultTypes: [EntryType] = [.meal, .walk, .poop, .pee]

    /// Long enough to be stable against a quiet week, short enough to follow a real change in
    /// routine (a course of medication ending, say).
    static let window: TimeInterval = 90 * 24 * 3600

    /// - Parameter refs: the view model's projection, **sorted by `occurredAt` descending** —
    ///   which is what lets this stop at the window edge instead of walking all 10,000.
    static func rankedTypes(from refs: [TimelineEntryRef], now: Date = .now) -> [EntryType] {
        let cutoff = now.addingTimeInterval(-window)
        var counts = [Int](repeating: 0, count: EntryType.storageCount)
        var total = 0

        for ref in refs {
            guard ref.occurredAt >= cutoff else { break }
            counts[ref.type.storageIndex] += 1
            total += 1
        }

        // A handful of entries isn't a habit, and ranking off two taps would make the bar
        // jitter for exactly the new users who can least afford a moving target.
        guard total >= slots * 2 else { return defaultTypes }

        let ranked = EntryType.allCases
            .filter { counts[$0.storageIndex] > 0 }
            .sorted { lhs, rhs in
                let (l, r) = (counts[lhs.storageIndex], counts[rhs.storageIndex])
                // Ties break on `storageIndex`, not `allCases` order or hash order — the bar
                // has to come out identical across launches for the same history.
                return l == r ? lhs.storageIndex < rhs.storageIndex : l > r
            }
            .prefix(slots)

        var result = Array(ranked)
        for fallback in defaultTypes where result.count < slots {
            if !result.contains(fallback) { result.append(fallback) }
        }
        return result
    }
}
