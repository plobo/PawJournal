import Foundation

/// The Day / Month / Year segmented control (spec §4.2).
enum TimelineMode: String, CaseIterable, Identifiable, Sendable {
    case day, month, year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: "Day"
        case .month: "Month"
        case .year: "Year"
        }
    }
}

/// One dot in a section header's heat strip (spec §4.2).
enum HeatLevel: Sendable, Equatable {
    case abnormal, normal, notLogged

    /// Worst-wins. A day with one abnormal stool and five normal ones is an abnormal day —
    /// averaging would hide exactly the signal the strip exists to surface.
    static func combine(_ lhs: HeatLevel, _ rhs: HeatLevel) -> HeatLevel {
        switch (lhs, rhs) {
        case (.abnormal, _), (_, .abnormal): .abnormal
        case (.normal, _), (_, .normal): .normal
        default: .notLogged
        }
    }
}

/// Per-type tallies, backed by a fixed-size array rather than a dictionary.
///
/// A `[EntryType: Int]` is the natural spelling, but Year mode merges ~1,100 of these on every
/// mode switch, and the hashing alone put it over the 16ms budget in acceptance criterion 1.
/// `EntryType` has a small, fixed case count, so an array indexed by case is a strictly better
/// fit: no hashing, no allocation churn, and merging becomes a flat integer add.
struct TypeCounts: Sendable, Equatable {
    private var storage: [Int]

    init() {
        storage = [Int](repeating: 0, count: EntryType.storageCount)
    }

    subscript(type: EntryType) -> Int {
        get { storage[type.storageIndex] }
        set { storage[type.storageIndex] = newValue }
    }

    mutating func increment(_ type: EntryType) {
        storage[type.storageIndex] += 1
    }

    mutating func add(_ other: TypeCounts) {
        for index in storage.indices {
            storage[index] += other.storage[index]
        }
    }

    var isEmpty: Bool { storage.allSatisfy { $0 == 0 } }
}

/// A `JournalEntry` projected into a flat, `Sendable` value.
///
/// The projection is the only place that touches `@Model` properties, and it happens once per
/// data change. Everything downstream — grouping, search, mode switching — works on these,
/// which is what keeps a mode switch off the O(entries) path.
struct TimelineEntryRef: Sendable, Identifiable, Equatable {
    let id: String
    /// Index into the source `[JournalEntry]`, so a row can fetch its model to render.
    let sourceIndex: Int
    let occurredAt: Date
    let type: EntryType
    /// `nil` for anything that isn't a poop entry.
    let heat: HeatLevel?
    /// Pre-lowercased search text. Built once so a keystroke doesn't re-derive it 10,000 times.
    let haystack: String
}

/// Entries for a single calendar day. The unit everything else is derived from.
struct DayBucket: Sendable, Equatable {
    let day: Date
    /// Range into the *filtered refs* array. Contiguous because refs are sorted by
    /// `occurredAt` descending, so a day's entries are always adjacent.
    let refRange: Range<Int>
    let typeCounts: TypeCounts
    let heat: HeatLevel

    var count: Int { refRange.count }
}

/// A rendered section. Carries **ranges**, never materialized rows — Year mode must not build
/// 12 months of entries eagerly (spec §4.2).
struct TimelineSection: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let count: Int
    let typeCounts: TypeCounts
    /// `nil` in Day mode; the spec only asks for a strip in Month/Year.
    let heat: [HeatLevel]?
    /// Range into `dayBuckets`.
    let bucketRange: Range<Int>
    /// Year mode only: the month rows this year expands into.
    let monthRows: [MonthRow]?
}

/// A month row inside a Year section. Expands in place — the spec offers navigation as an
/// alternative but prefers expand-in-place to honor "one screen".
struct MonthRow: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let count: Int
    let heat: [HeatLevel]
    let bucketRange: Range<Int>
}

extension TimelineSection {
    /// "31 entries · 4 poop · 1 vomit · 12 walks" (spec §4.2).
    ///
    /// Deliberately not the top types by volume — meals and walks would crowd out the two
    /// that actually matter. Poop and vomit lead because they're what a worried owner scans for.
    var summaryChips: [String] {
        var chips = ["\(count) \(count == 1 ? "entry" : "entries")"]
        for type in [EntryType.poop, .vomit, .walk, .medication] where typeCounts[type] > 0 {
            let n = typeCounts[type]
            chips.append("\(n) \(Self.pluralize(type, count: n))")
            if chips.count == 4 { break }
        }
        return chips
    }

    private static func pluralize(_ type: EntryType, count: Int) -> String {
        switch type {
        case .poop: "poop"
        case .vomit: count == 1 ? "vomit" : "vomits"
        case .walk: count == 1 ? "walk" : "walks"
        case .medication: count == 1 ? "med" : "meds"
        default: type.displayName.lowercased()
        }
    }
}
