import Foundation

/// Pure grouping logic for the Timeline (spec §4.2).
///
/// Deliberately free of SwiftData and SwiftUI so it can be unit-tested and perf-measured
/// directly, without a simulator, a container, or a view.
///
/// The shape of the pipeline is what delivers the <16 ms mode switch at 10k entries:
///
///     refs ──(once, O(n))──▶ dayBuckets ──(per switch, O(days))──▶ sections
///
/// Folding to day buckets first means a Day→Month→Year switch touches ~365 buckets rather
/// than 10,000 entries. Re-deriving sections straight from entries would be ~30× more work
/// for an identical result.
enum TimelineGrouper {

    // MARK: - Day buckets

    /// Folds sorted refs into per-day buckets in a single pass.
    ///
    /// - Precondition: `refs` is sorted by `occurredAt` **descending** — the same order the
    ///   `@Query` uses. That's what makes a day's entries contiguous, so this is O(n) with no
    ///   dictionary of days and no sorting.
    static func dayBuckets(from refs: [TimelineEntryRef], calendar: Calendar = .current) -> [DayBucket] {
        guard !refs.isEmpty else { return [] }

        var buckets: [DayBucket] = []
        buckets.reserveCapacity(refs.count / 4)

        var startIndex = 0
        var dayStart = calendar.startOfDay(for: refs[0].occurredAt)
        var typeCounts = TypeCounts()
        var heat: HeatLevel = .notLogged

        func flush(endIndex: Int) {
            buckets.append(DayBucket(
                day: dayStart,
                refRange: startIndex..<endIndex,
                typeCounts: typeCounts,
                heat: heat
            ))
        }

        for (index, ref) in refs.enumerated() {
            // Descending order means anything at or after `dayStart` is still the same day.
            // Only a boundary costs a `startOfDay` call — ~365 of them instead of 10,000.
            if ref.occurredAt < dayStart {
                flush(endIndex: index)
                startIndex = index
                dayStart = calendar.startOfDay(for: ref.occurredAt)
                typeCounts = TypeCounts()
                heat = .notLogged
            }
            typeCounts.increment(ref.type)
            if let entryHeat = ref.heat {
                heat = HeatLevel.combine(heat, entryHeat)
            }
        }
        flush(endIndex: refs.count)

        return buckets
    }

    // MARK: - Sections

    static func sections(
        mode: TimelineMode,
        dayBuckets: [DayBucket],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [TimelineSection] {
        let formatters = Formatters(calendar: calendar)
        switch mode {
        case .day: return daySections(dayBuckets, calendar: calendar, now: now, formatters: formatters)
        case .month: return monthSections(dayBuckets, calendar: calendar, formatters: formatters)
        case .year: return yearSections(dayBuckets, calendar: calendar, formatters: formatters)
        }
    }

    private static func daySections(_ buckets: [DayBucket], calendar: Calendar, now: Date, formatters: Formatters) -> [TimelineSection] {
        buckets.enumerated().map { index, bucket in
            TimelineSection(
                id: Self.dayID(bucket.day),
                title: dayTitle(bucket.day, calendar: calendar, now: now, formatters: formatters),
                count: bucket.count,
                typeCounts: bucket.typeCounts,
                heat: nil,
                bucketRange: index..<(index + 1),
                monthRows: nil
            )
        }
    }

    private static func monthSections(_ buckets: [DayBucket], calendar: Calendar, formatters: Formatters) -> [TimelineSection] {
        runs(of: buckets, calendar: calendar, granularity: .month).map { run in
            let range = run.range
            let monthStart = run.periodStart
            return TimelineSection(
                id: Self.monthID(monthStart),
                title: formatters.monthAndYear.string(from: monthStart),
                count: totalCount(buckets, range),
                typeCounts: mergedTypeCounts(buckets, range),
                heat: monthHeatStrip(buckets, range, monthStart: monthStart, calendar: calendar),
                bucketRange: range,
                monthRows: nil
            )
        }
    }

    private static func yearSections(_ buckets: [DayBucket], calendar: Calendar, formatters: Formatters) -> [TimelineSection] {
        runs(of: buckets, calendar: calendar, granularity: .year).map { run in
            let range = run.range
            let yearStart = run.periodStart

            // The 12 month rows. Cheap — they carry ranges, not entries, so an unexpanded
            // year costs 12 small structs rather than a year of rows (spec §4.2).
            let monthRuns = runs(of: buckets, calendar: calendar, granularity: .month, within: range)
            let monthStrips = monthRuns.map { monthRun in
                monthHeatStrip(buckets, monthRun.range, monthStart: monthRun.periodStart, calendar: calendar)
            }
            let monthRows = zip(monthRuns, monthStrips).map { monthRun, strip in
                MonthRow(
                    id: Self.monthID(monthRun.periodStart),
                    title: formatters.monthOnly.string(from: monthRun.periodStart),
                    count: totalCount(buckets, monthRun.range),
                    heat: strip,
                    bucketRange: monthRun.range
                )
            }

            return TimelineSection(
                id: Self.yearID(yearStart),
                title: formatters.year.string(from: yearStart),
                count: totalCount(buckets, range),
                typeCounts: mergedTypeCounts(buckets, range),
                // Folded from the month strips rather than walked from the buckets again.
                // The month pass already visited every bucket in this year; a second pass was
                // ~40% of the Year-mode budget for an identical answer.
                heat: yearHeatStrip(monthRuns: monthRuns, monthStrips: monthStrips,
                                    yearStart: yearStart, calendar: calendar),
                bucketRange: range,
                monthRows: monthRows
            )
        }
    }

    // MARK: - Runs

    private struct Run {
        let periodStart: Date
        let range: Range<Int>
    }

    /// Walks the (descending) buckets and cuts a run each time the calendar period changes.
    /// Buckets are already day-ordered, so periods are contiguous — same trick as `dayBuckets`.
    private static func runs(
        of buckets: [DayBucket],
        calendar: Calendar,
        granularity: Calendar.Component,
        within bounds: Range<Int>? = nil
    ) -> [Run] {
        let slice = bounds ?? 0..<buckets.count
        guard !slice.isEmpty else { return [] }

        var result: [Run] = []
        var start = slice.lowerBound
        var periodStart = calendar.dateInterval(of: granularity, for: buckets[start].day)?.start
            ?? buckets[start].day

        for index in slice {
            if buckets[index].day < periodStart {
                result.append(Run(periodStart: periodStart, range: start..<index))
                start = index
                periodStart = calendar.dateInterval(of: granularity, for: buckets[index].day)?.start
                    ?? buckets[index].day
            }
        }
        result.append(Run(periodStart: periodStart, range: start..<slice.upperBound))
        return result
    }

    // MARK: - Aggregation

    private static func totalCount(_ buckets: [DayBucket], _ range: Range<Int>) -> Int {
        var total = 0
        for index in range { total += buckets[index].count }
        return total
    }

    private static func mergedTypeCounts(_ buckets: [DayBucket], _ range: Range<Int>) -> TypeCounts {
        var merged = TypeCounts()
        for index in range {
            merged.add(buckets[index].typeCounts)
        }
        return merged
    }

    /// One dot per day of the month — including days with nothing logged, which is the gray
    /// that makes a gap visible.
    private static func monthHeatStrip(
        _ buckets: [DayBucket],
        _ range: Range<Int>,
        monthStart: Date,
        calendar: Calendar
    ) -> [HeatLevel] {
        guard let interval = calendar.dateInterval(of: .month, for: monthStart) else { return [] }
        let dayCount = Self.dayOffset(from: interval.start, to: interval.end)
        guard dayCount > 0 else { return [] }

        var days = [HeatLevel](repeating: .notLogged, count: dayCount)
        for index in range {
            let bucket = buckets[index]
            guard bucket.heat != .notLogged else { continue }
            let offset = Self.dayOffset(from: interval.start, to: bucket.day)
            guard offset >= 0, offset < dayCount else { continue }
            days[offset] = HeatLevel.combine(days[offset], bucket.heat)
        }
        return days
    }

    /// The year strip, folded from the per-month strips instead of re-walking the buckets.
    ///
    /// A year is 365 dots and cannot fit on a phone, so it's downsampled to one dot per week.
    /// Worst-wins on collapse, so a single abnormal day is never averaged away — under-flagging
    /// would hide the exact signal the strip exists to surface. Per-day granularity survives
    /// where it's readable: on each month row inside the expanded year.
    ///
    /// Each month's dots land at their real day offset within the year, so months with nothing
    /// logged stay gray rather than being squeezed out — the gap is the point.
    private static func yearHeatStrip(
        monthRuns: [Run],
        monthStrips: [[HeatLevel]],
        yearStart: Date,
        calendar: Calendar
    ) -> [HeatLevel] {
        guard let yearInterval = calendar.dateInterval(of: .year, for: yearStart) else { return [] }
        let dayCount = dayOffset(from: yearInterval.start, to: yearInterval.end)
        guard dayCount > 0 else { return [] }

        var slots = [HeatLevel](repeating: .notLogged, count: 52)
        for (run, strip) in zip(monthRuns, monthStrips) {
            let monthOffset = dayOffset(from: yearInterval.start, to: run.periodStart)
            for (dayInMonth, level) in strip.enumerated() where level != .notLogged {
                let dayInYear = monthOffset + dayInMonth
                guard dayInYear >= 0, dayInYear < dayCount else { continue }
                let slot = min(dayInYear * 52 / dayCount, 51)
                slots[slot] = HeatLevel.combine(slots[slot], level)
            }
        }
        return slots
    }

    /// Whole days between two **day-start** instants in the same timezone.
    ///
    /// `Calendar.dateComponents` is the obvious way to do this and is correct, but it costs
    /// ~15µs — and the heat strips call this once per day bucket, which is ~2,200 calls in Year
    /// mode. That alone was 37ms, busting the 16ms budget in acceptance criterion 1.
    ///
    /// Both arguments are day starts, so their difference is always a whole number of days
    /// give or take a DST shift (±1h, or ±30m in a few zones). Adding half a day before the
    /// integer division absorbs that skew: a 23-hour day still rounds to 1, a 25-hour day
    /// still rounds to 1. Only valid for day-start instants — don't reuse it for arbitrary dates.
    ///
    /// Rounds down rather than truncating: `Int()` rounds toward zero, which would map a day
    /// *before* `start` to offset 0 and silently paint the wrong dot instead of failing a guard.
    private static func dayOffset(from start: Date, to end: Date) -> Int {
        let seconds = end.timeIntervalSince(start)
        return Int(((seconds + 43_200) / 86_400).rounded(.down))
    }


    // MARK: - Titles

    /// Stable identity for collapse state.
    ///
    /// Derived from the period's start instant, not from a formatted string: a section must not
    /// lose its expanded state because the locale or display format changed. Also keeps the
    /// hot path free of `dateComponents`, which at ~1,100 day sections is real time.
    private static func dayID(_ date: Date) -> String { "day-\(Int(date.timeIntervalSince1970))" }
    private static func monthID(_ date: Date) -> String { "month-\(Int(date.timeIntervalSince1970))" }
    private static func yearID(_ date: Date) -> String { "year-\(Int(date.timeIntervalSince1970))" }

    /// Date formatting must use the **same** calendar the grouping used.
    ///
    /// `Date.formatted()` silently formats in the device's timezone, which sits one month off
    /// the grouping whenever the two disagree — a bug that hides in production (both are
    /// `.current`) and only shows up under a fixed test calendar or a traveling user.
    ///
    /// `DateFormatter` is also far cheaper than a `FormatStyle` per call, which matters when a
    /// three-year journal has ~1,100 day sections to title.
    struct Formatters {
        let dayInYear: DateFormatter
        let monthAndYear: DateFormatter
        let monthOnly: DateFormatter
        let year: DateFormatter

        init(calendar: Calendar) {
            func make(_ template: String) -> DateFormatter {
                let formatter = DateFormatter()
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.locale = calendar.locale ?? .current
                formatter.setLocalizedDateFormatFromTemplate(template)
                return formatter
            }
            dayInYear = make("EEEEMMMd")
            monthAndYear = make("MMMMyyyy")
            monthOnly = make("MMMM")
            year = make("yyyy")
        }
    }

    static func dayTitle(_ day: Date, calendar: Calendar, now: Date, formatters: Formatters) -> String {
        // Compared against `now`, not the system clock: a timeline left open past midnight
        // must not keep calling yesterday "Today".
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return formatters.dayInYear.string(from: day)
    }

    // MARK: - Default collapse state

    /// Month mode: current month expanded, older collapsed (spec §4.2).
    /// Year mode: years start expanded so the 12 month rows are visible; the *months* are what
    /// expand into entries.
    static func defaultExpandedIDs(
        mode: TimelineMode,
        sections: [TimelineSection],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> Set<String> {
        switch mode {
        case .day:
            return Set(sections.map(\.id))
        case .month:
            guard let monthStart = calendar.dateInterval(of: .month, for: now)?.start else { return [] }
            let currentID = monthID(monthStart)
            return Set(sections.map(\.id).filter { $0 == currentID })
        case .year:
            return Set(sections.map(\.id))
        }
    }
}
