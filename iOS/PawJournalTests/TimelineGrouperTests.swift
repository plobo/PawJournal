import Foundation
import Testing

@testable import PawJournal

/// A fixed calendar and clock. Grouping is date arithmetic, and tests that drift with the
/// machine's timezone or the day they run on are worse than no tests.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.locale = Locale(identifier: "en_US_POSIX")
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func ref(
    _ occurredAt: Date,
    _ type: EntryType = .meal,
    heat: HeatLevel? = nil,
    haystack: String = "",
    index: Int = 0
) -> TimelineEntryRef {
    TimelineEntryRef(
        id: UUID().uuidString,
        sourceIndex: index,
        occurredAt: occurredAt,
        type: type,
        heat: heat,
        haystack: haystack
    )
}

/// Builds refs already sorted descending — the order the `@Query` guarantees and the grouper
/// requires.
private func refs(_ dates: [Date], type: EntryType = .meal) -> [TimelineEntryRef] {
    dates.sorted(by: >).enumerated().map { ref($0.element, type, index: $0.offset) }
}

@Suite("Day bucketing")
struct DayBucketTests {

    @Test("Entries on the same day fold into one bucket")
    func groupsByDay() {
        let input = refs([date(2026, 7, 14, 9), date(2026, 7, 14, 18), date(2026, 7, 13, 8)])
        let buckets = TimelineGrouper.dayBuckets(from: input, calendar: calendar)

        #expect(buckets.count == 2)
        #expect(buckets[0].count == 2)
        #expect(buckets[1].count == 1)
    }

    @Test("Buckets stay in descending day order and partition every entry exactly once")
    func bucketsPartitionInput() {
        let input = refs((1...40).map { date(2026, 6, ($0 % 28) + 1, $0 % 24) })
        let buckets = TimelineGrouper.dayBuckets(from: input, calendar: calendar)

        #expect(buckets.map(\.count).reduce(0, +) == input.count)
        // Contiguous, non-overlapping ranges covering the whole array.
        var expectedStart = 0
        for bucket in buckets {
            #expect(bucket.refRange.lowerBound == expectedStart)
            expectedStart = bucket.refRange.upperBound
        }
        #expect(expectedStart == input.count)
        #expect(buckets.map(\.day) == buckets.map(\.day).sorted(by: >))
    }

    @Test("An empty journal produces no buckets rather than a phantom day")
    func emptyInput() {
        #expect(TimelineGrouper.dayBuckets(from: [], calendar: calendar).isEmpty)
    }

    @Test("Type counts are tallied per day")
    func typeCounts() {
        let input = [
            ref(date(2026, 7, 14, 10), .poop, index: 0),
            ref(date(2026, 7, 14, 9), .poop, index: 1),
            ref(date(2026, 7, 14, 8), .walk, index: 2),
        ]
        let buckets = TimelineGrouper.dayBuckets(from: input, calendar: calendar)

        #expect(buckets[0].typeCounts[.poop] == 2)
        #expect(buckets[0].typeCounts[.walk] == 1)
        #expect(buckets[0].typeCounts[.vomit] == 0)
    }

    @Test("One abnormal stool makes the whole day abnormal")
    func heatWorstWins() {
        let input = [
            ref(date(2026, 7, 14, 10), .poop, heat: .normal, index: 0),
            ref(date(2026, 7, 14, 9), .poop, heat: .abnormal, index: 1),
            ref(date(2026, 7, 14, 8), .poop, heat: .normal, index: 2),
        ]
        let buckets = TimelineGrouper.dayBuckets(from: input, calendar: calendar)
        #expect(buckets[0].heat == .abnormal)
    }

    @Test("A day with no poop logged reads as notLogged, not as normal")
    func heatAbsent() {
        let buckets = TimelineGrouper.dayBuckets(from: refs([date(2026, 7, 14)], type: .walk), calendar: calendar)
        #expect(buckets[0].heat == .notLogged)
    }
}

@Suite("Section grouping")
struct SectionGroupingTests {

    private var sample: [DayBucket] {
        // Spans two years and several months, so month/year cuts are actually exercised.
        let dates = [
            date(2026, 7, 14), date(2026, 7, 2), date(2026, 6, 30),
            date(2026, 1, 5), date(2025, 12, 31), date(2025, 3, 1),
        ]
        return TimelineGrouper.dayBuckets(from: refs(dates), calendar: calendar)
    }

    @Test("Day mode makes one section per day")
    func dayMode() {
        let sections = TimelineGrouper.sections(mode: .day, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
        #expect(sections.count == 6)
        #expect(sections.allSatisfy { $0.count == 1 })
    }

    @Test("Day headers read Today and Yesterday before falling back to a date")
    func dayTitles() {
        let now = date(2026, 7, 14)
        let buckets = TimelineGrouper.dayBuckets(
            from: refs([date(2026, 7, 14), date(2026, 7, 13), date(2026, 7, 10)]),
            calendar: calendar
        )
        let titles = TimelineGrouper.sections(mode: .day, dayBuckets: buckets, calendar: calendar, now: now).map(\.title)

        #expect(titles[0] == "Today")
        #expect(titles[1] == "Yesterday")
        #expect(titles[2] != "Today" && titles[2] != "Yesterday")
    }

    @Test("Month mode cuts a section per calendar month")
    func monthMode() {
        let sections = TimelineGrouper.sections(mode: .month, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
        // 2026-07, 2026-06, 2026-01, 2025-12, 2025-03
        #expect(sections.count == 5)
        #expect(sections[0].count == 2)  // July has two days
    }

    @Test("Year mode makes a section per year, each carrying its month rows")
    func yearMode() {
        let sections = TimelineGrouper.sections(mode: .year, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))

        #expect(sections.count == 2)
        #expect(sections.map(\.title) == ["2026", "2025"])
        #expect(sections[0].count == 4)
        #expect(sections[1].count == 2)
        // Year sections carry month rows, not raw entries (spec §4.2).
        #expect(sections[0].monthRows?.map(\.title) == ["July", "June", "January"])
        #expect(sections[1].monthRows?.map(\.title) == ["December", "March"])
    }

    @Test("Only months with entries become rows — no empty filler")
    func yearModeSkipsEmptyMonths() {
        let sections = TimelineGrouper.sections(mode: .year, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
        #expect(sections[0].monthRows?.count == 3)
    }

    @Test("Section counts across every mode agree with the entry total")
    func countsAgreeAcrossModes() {
        for mode in TimelineMode.allCases {
            let sections = TimelineGrouper.sections(mode: mode, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
            #expect(sections.map(\.count).reduce(0, +) == 6, "mode \(mode) miscounted")
        }
    }

    @Test("Month rows sum to their year's count")
    func monthRowsSumToYear() {
        let sections = TimelineGrouper.sections(mode: .year, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
        for section in sections {
            let rowTotal = (section.monthRows ?? []).map(\.count).reduce(0, +)
            #expect(rowTotal == section.count)
        }
    }

    @Test("Section IDs are stable and unique, so collapse state survives a regroup")
    func sectionIDsStable() {
        for mode in TimelineMode.allCases {
            let first = TimelineGrouper.sections(mode: mode, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
            let second = TimelineGrouper.sections(mode: mode, dayBuckets: sample, calendar: calendar, now: date(2026, 7, 14))
            #expect(first.map(\.id) == second.map(\.id))
            #expect(Set(first.map(\.id)).count == first.count)
        }
    }
}

@Suite("Heat strip")
struct HeatStripTests {

    @Test("A month strip has one dot per day of that month")
    func monthStripLength() {
        let buckets = TimelineGrouper.dayBuckets(
            from: [ref(date(2026, 2, 14), .poop, heat: .abnormal)],
            calendar: calendar
        )
        let sections = TimelineGrouper.sections(mode: .month, dayBuckets: buckets, calendar: calendar, now: date(2026, 2, 14))

        #expect(sections[0].heat?.count == 28)  // February 2026
    }

    @Test("Days with nothing logged stay gray, and the logged day lands on its own index")
    func stripPositionsDays() {
        let buckets = TimelineGrouper.dayBuckets(
            from: [ref(date(2026, 4, 3), .poop, heat: .abnormal)],
            calendar: calendar
        )
        let strip = try! #require(
            TimelineGrouper.sections(mode: .month, dayBuckets: buckets, calendar: calendar, now: date(2026, 4, 3))[0].heat
        )

        #expect(strip.count == 30)
        #expect(strip[2] == .abnormal)  // the 3rd is index 2
        #expect(strip.filter { $0 == .abnormal }.count == 1)
        #expect(strip.filter { $0 == .notLogged }.count == 29)
    }

    @Test("A year strip downsamples to weeks and never averages an abnormal day away")
    func yearStripDownsamples() {
        let buckets = TimelineGrouper.dayBuckets(
            from: [ref(date(2026, 8, 20), .poop, heat: .abnormal)],
            calendar: calendar
        )
        let strip = try! #require(
            TimelineGrouper.sections(mode: .year, dayBuckets: buckets, calendar: calendar, now: date(2026, 8, 20))[0].heat
        )

        // 365 dots can't fit on a phone; weekly is the documented compromise.
        #expect(strip.count == 52)
        #expect(strip.contains(.abnormal))
    }

    @Test("Day sections carry no strip")
    func dayModeHasNoStrip() {
        let buckets = TimelineGrouper.dayBuckets(from: [ref(date(2026, 7, 14), .poop, heat: .normal)], calendar: calendar)
        let sections = TimelineGrouper.sections(mode: .day, dayBuckets: buckets, calendar: calendar, now: date(2026, 7, 14))
        #expect(sections[0].heat == nil)
    }
}

@Suite("Summary chips")
struct SummaryChipTests {

    @Test("Chips lead with the total, then the types an owner scans for")
    func chipContent() {
        var input: [TimelineEntryRef] = []
        var index = 0
        func add(_ type: EntryType, _ n: Int, day: Int) {
            for i in 0..<n {
                input.append(ref(date(2026, 7, day, 23 - (i % 23)), type, index: index)); index += 1
            }
        }
        add(.meal, 14, day: 14)
        add(.walk, 12, day: 13)
        add(.poop, 4, day: 12)
        add(.vomit, 1, day: 11)

        let sorted = input.sorted { $0.occurredAt > $1.occurredAt }
        let buckets = TimelineGrouper.dayBuckets(from: sorted, calendar: calendar)
        let section = TimelineGrouper.sections(mode: .month, dayBuckets: buckets, calendar: calendar, now: date(2026, 7, 14))[0]

        // Mirrors the spec's own example: "31 entries · 4 poop · 1 vomit · 12 walks".
        #expect(section.summaryChips == ["31 entries", "4 poop", "1 vomit", "12 walks"])
    }

    @Test("A single entry isn't pluralized")
    func singularEntry() {
        let buckets = TimelineGrouper.dayBuckets(from: refs([date(2026, 7, 14)]), calendar: calendar)
        let section = TimelineGrouper.sections(mode: .month, dayBuckets: buckets, calendar: calendar, now: date(2026, 7, 14))[0]
        #expect(section.summaryChips.first == "1 entry")
    }
}

@Suite("Default collapse state")
struct CollapseStateTests {

    @Test("Month mode expands the current month and collapses older ones")
    func monthDefaults() {
        let now = date(2026, 7, 14)
        let buckets = TimelineGrouper.dayBuckets(
            from: refs([date(2026, 7, 14), date(2026, 6, 1), date(2025, 12, 1)]),
            calendar: calendar
        )
        let sections = TimelineGrouper.sections(mode: .month, dayBuckets: buckets, calendar: calendar, now: now)
        let expanded = TimelineGrouper.defaultExpandedIDs(mode: .month, sections: sections, calendar: calendar, now: now)

        #expect(expanded.count == 1)
        #expect(expanded.contains(sections[0].id))  // July 2026
    }

    @Test("Year mode expands years, so the month rows are visible")
    func yearDefaults() {
        let now = date(2026, 7, 14)
        let buckets = TimelineGrouper.dayBuckets(from: refs([date(2026, 7, 14), date(2025, 12, 1)]), calendar: calendar)
        let sections = TimelineGrouper.sections(mode: .year, dayBuckets: buckets, calendar: calendar, now: now)
        let expanded = TimelineGrouper.defaultExpandedIDs(mode: .year, sections: sections, calendar: calendar, now: now)

        #expect(expanded == Set(sections.map(\.id)))
    }
}

@Suite("Performance — acceptance criterion 1")
struct TimelinePerformanceTests {

    /// 10,000 entries spread over ~3 years, which is what the criterion describes.
    private static func largeDataset() -> [TimelineEntryRef] {
        var rng = SeedableRandom(seed: 7)
        let start = date(2023, 1, 1)
        let refs = (0..<10_000).map { index -> TimelineEntryRef in
            let offset = TimeInterval(rng.next(upTo: 3 * 365 * 24 * 3600))
            let type: EntryType = index % 8 == 0 ? .poop : .meal
            return ref(
                start.addingTimeInterval(offset),
                type,
                heat: type == .poop ? (index % 3 == 0 ? .abnormal : .normal) : nil,
                index: index
            )
        }
        return refs.sorted { $0.occurredAt > $1.occurredAt }
    }

    /// **Acceptance criterion 1**: "Timeline switches Day → Month → Year in < 16 ms with
    /// 10,000 entries."
    ///
    /// This measures the switch specifically — buckets are built once up front, exactly as the
    /// view model caches them, so what's timed is what a tap on the segmented control costs.
    @Test("A mode switch stays under 16 ms at 10,000 entries")
    func modeSwitchUnder16ms() {
        let dataset = Self.largeDataset()
        let buckets = TimelineGrouper.dayBuckets(from: dataset, calendar: calendar)
        let now = date(2026, 7, 14)

        // Warm up, so the first measured switch isn't paying for lazy one-time setup.
        for mode in TimelineMode.allCases {
            _ = TimelineGrouper.sections(mode: mode, dayBuckets: buckets, calendar: calendar, now: now)
        }

        for mode in TimelineMode.allCases {
            let start = ContinuousClock.now
            let sections = TimelineGrouper.sections(mode: mode, dayBuckets: buckets, calendar: calendar, now: now)
            let elapsed = ContinuousClock.now - start

            #expect(sections.map(\.count).reduce(0, +) == 10_000)
            #expect(elapsed < .milliseconds(16), "\(mode) regrouped in \(elapsed), budget is 16ms")
        }
    }

    @Test("Bucketing 10,000 entries stays well inside a frame")
    func bucketBuildIsFast() {
        let dataset = Self.largeDataset()

        let start = ContinuousClock.now
        let buckets = TimelineGrouper.dayBuckets(from: dataset, calendar: calendar)
        let elapsed = ContinuousClock.now - start

        #expect(buckets.map(\.count).reduce(0, +) == 10_000)
        // Only runs when the data or the search text changes, not on a mode switch — but it's
        // on the keystroke path for search, so it gets a frame budget too.
        #expect(elapsed < .milliseconds(16), "bucketing took \(elapsed)")
    }
}

@Suite("TypeCounts")
struct TypeCountsTests {

    /// `EntryType.storageCount` is hand-written and indexes a fixed-size array. Adding a case
    /// without bumping it would crash on an out-of-bounds write, so pin the two together.
    @Test("storageCount matches the number of cases")
    func storageCountMatchesCases() {
        #expect(EntryType.storageCount == EntryType.allCases.count)
    }

    /// Every case must map to a distinct slot, or two entry types would share a tally.
    @Test("storageIndex is a unique, dense index over every case")
    func storageIndicesAreUniqueAndDense() {
        let indices = EntryType.allCases.map(\.storageIndex)
        #expect(Set(indices).count == EntryType.allCases.count)
        #expect(indices.min() == 0)
        #expect(indices.max() == EntryType.allCases.count - 1)
    }

    @Test("Counting and merging behave like the dictionary they replaced")
    func countingAndMerging() {
        var a = TypeCounts()
        #expect(a.isEmpty)
        a.increment(.poop)
        a.increment(.poop)
        a.increment(.walk)

        var b = TypeCounts()
        b.increment(.poop)
        b.increment(.vomit)

        a.add(b)

        #expect(a[.poop] == 3)
        #expect(a[.walk] == 1)
        #expect(a[.vomit] == 1)
        #expect(a[.meal] == 0)
        #expect(!a.isEmpty)
    }
}
