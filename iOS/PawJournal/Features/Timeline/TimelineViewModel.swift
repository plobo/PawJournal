import Foundation
import Observation

/// Grouping state for the Timeline (spec §4.2).
///
/// The view owns the `@Query`; this owns everything derived from it. The split matters: the
/// spec mandates one query and grouping in the view model, so switching Day/Month/Year never
/// touches the store.
///
/// Caching contract — the reason a mode switch is O(days) and not O(entries):
/// - `refs` and `dayBuckets` rebuild only when the **entries** or the **search text** change.
/// - `sections` rebuilds on a mode switch, from `dayBuckets` alone.
@MainActor
@Observable
final class TimelineViewModel {
    /// Set through `setMode` / `setSearchText` rather than written directly.
    ///
    /// `didSet` would be the tidy spelling, but `@Observable` rewrites stored properties into
    /// computed ones, so property observers don't survive the macro. Explicit setters also make
    /// the cost visible at the call site: a mode change re-derives sections, while a search
    /// change re-derives refs and buckets too.
    private(set) var mode: TimelineMode = .day
    private(set) var searchText: String = ""

    private(set) var sections: [TimelineSection] = []
    private(set) var refs: [TimelineEntryRef] = []
    private(set) var dayBuckets: [DayBucket] = []
    private(set) var expandedIDs: Set<String> = []
    private(set) var isSyncing = false

    /// The quick-add bar's four chips (spec §4.3). Derived from history, so it lives with the
    /// rest of what's derived from the query.
    private(set) var quickAddTypes: [EntryType] = QuickAdd.defaultTypes

    /// Every ref built from the last `update(with:)`, before search narrows them.
    private var allRefs: [TimelineEntryRef] = []
    private let calendar: Calendar

    /// Optional so the grouper tests — which are the §4.2 performance budget — can build a view
    /// model without standing up a sync stack they never exercise.
    private let syncEngine: SyncEngine?

    init(calendar: Calendar = .current, syncEngine: SyncEngine? = nil) {
        self.calendar = calendar
        self.syncEngine = syncEngine
    }

    // MARK: - Input

    /// Called by the view when the `@Query` delivers new results.
    ///
    /// This is the one place that reads `@Model` properties, and the only O(entries) step —
    /// hence the identity check: SwiftUI re-runs `body` freely, and re-projecting 10,000
    /// entries on every pass would defeat the whole design.
    func update(with entries: [JournalEntry]) {
        guard hasChanged(entries) else { return }
        allRefs = Self.project(entries)
        // Off `allRefs`, not `refs`: the chips rank on what the dog's history actually is, and
        // a search is a lens on that history, not a change to it. Bounded by the 90-day window
        // rather than the full 10,000 rows.
        quickAddTypes = QuickAdd.rankedTypes(from: allRefs)
        rebuildFromRefs()
    }

    private var lastSignature: (count: Int, firstID: String?, lastID: String?, newestUpdatedAt: Date?) = (0, nil, nil, nil)

    /// A cheap proxy for "the query results changed": count, the endpoints, and the newest
    /// `updatedAt`. Catches insert, delete, reorder, and in-place edit without walking 10,000
    /// rows to compare them.
    ///
    /// The `updatedAt` term is what covers an edit that changes no structure — a note rewritten
    /// or a poop score corrected moves no row, but does move the heat strip and the search
    /// haystack.
    private func hasChanged(_ entries: [JournalEntry]) -> Bool {
        let signature = (
            count: entries.count,
            firstID: entries.first?.id,
            lastID: entries.last?.id,
            // `lazy` so this doesn't allocate a 10,000-element array just to take a max.
            newestUpdatedAt: entries.lazy.map(\.updatedAt).max()
        )
        guard signature == lastSignature else {
            lastSignature = signature
            return true
        }
        return false
    }

    static func project(_ entries: [JournalEntry]) -> [TimelineEntryRef] {
        entries.enumerated().map { index, entry in
            let type = entry.typeValue
            return TimelineEntryRef(
                id: entry.id,
                sourceIndex: index,
                occurredAt: entry.occurredAt,
                type: type,
                heat: Self.heat(for: entry, type: type),
                haystack: Self.haystack(for: entry, type: type)
            )
        }
    }

    /// Decodes `detailsJSON` only for poop entries — the only type the strip cares about —
    /// so the projection isn't 10,000 JSON decodes.
    private static func heat(for entry: JournalEntry, type: EntryType) -> HeatLevel? {
        guard type == .poop else { return nil }
        guard let data = entry.detailsJSON,
              let details = try? JSONDecoder.pawJournal.decode(EntryDetails.self, from: data),
              case .poop(let payload) = details
        else {
            // Logged as poop but with no detail recorded: it happened, and it wasn't flagged.
            return .normal
        }
        return payload.isAbnormal ? .abnormal : .normal
    }

    private static func haystack(for entry: JournalEntry, type: EntryType) -> String {
        var parts = [type.displayName]
        if let notes = entry.notes { parts.append(notes) }
        parts.append(contentsOf: entry.tags)
        return parts.joined(separator: " ").lowercased()
    }

    // MARK: - Derivation

    private func rebuildFromRefs() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        refs = query.isEmpty ? allRefs : allRefs.filter { $0.haystack.contains(query) }
        dayBuckets = TimelineGrouper.dayBuckets(from: refs, calendar: calendar)
        rebuildSections()
    }

    private func rebuildSections() {
        sections = TimelineGrouper.sections(mode: mode, dayBuckets: dayBuckets, calendar: calendar)
        // Preserve what the user already opened; apply the mode's default to sections that are
        // new to them. Collapsing a section someone deliberately opened would be obnoxious.
        let defaults = TimelineGrouper.defaultExpandedIDs(mode: mode, sections: sections, calendar: calendar)
        let known = Set(sections.map(\.id))
        expandedIDs = defaults.union(expandedIDs.intersection(known))
    }

    // MARK: - Interaction

    /// O(days) — re-derives sections from the cached buckets. Never touches the store.
    func setMode(_ newMode: TimelineMode) {
        guard newMode != mode else { return }
        mode = newMode
        rebuildSections()
    }

    /// O(entries) — search narrows the refs, so buckets and sections both rebuild.
    func setSearchText(_ newValue: String) {
        guard newValue != searchText else { return }
        searchText = newValue
        rebuildFromRefs()
    }

    func isExpanded(_ id: String) -> Bool { expandedIDs.contains(id) }

    func toggle(_ id: String) {
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
    }

    /// Refs for a section, resolved lazily at render time.
    func refs(in section: TimelineSection) -> ArraySlice<TimelineEntryRef> {
        guard let lower = dayBuckets[safe: section.bucketRange.lowerBound]?.refRange.lowerBound,
              let upper = dayBuckets[safe: section.bucketRange.upperBound - 1]?.refRange.upperBound
        else { return [] }
        return refs[lower..<upper]
    }

    func refs(in monthRow: MonthRow) -> ArraySlice<TimelineEntryRef> {
        guard let lower = dayBuckets[safe: monthRow.bucketRange.lowerBound]?.refRange.lowerBound,
              let upper = dayBuckets[safe: monthRow.bucketRange.upperBound - 1]?.refRange.upperBound
        else { return [] }
        return refs[lower..<upper]
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Sync

    /// Pull-to-refresh triggers a sync, not a re-fetch (spec §4.2) — the store is already the
    /// source of truth, so re-fetching would be theater.
    ///
    /// Nothing is awaited on the UI's behalf here: `@Query` has already delivered every local
    /// row, and the merge writes into the same store, so the list updates itself when the pull
    /// lands. The spinner reflects the network, not the data.
    func sync() async {
        guard let syncEngine else { return }
        isSyncing = true
        defer { isSyncing = false }
        await syncEngine.sync()
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
