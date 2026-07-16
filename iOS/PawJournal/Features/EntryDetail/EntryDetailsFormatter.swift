import Foundation

/// Renders an `EntryDetails` payload into label/value rows for the detail view and the share
/// text (spec §4.4).
///
/// A plain value-type function over value types, so it's testable without a store, a view, or
/// a `ModelContext` — and so the detail screen and the share sheet can't drift into describing
/// the same entry two different ways.
enum EntryDetailsFormatter {
    struct Row: Identifiable, Equatable {
        let label: String
        let value: String
        var id: String { label }
    }

    static func rows(for details: EntryDetails) -> [Row] {
        switch details {
        case .meal(let p): meal(p)
        case .walk(let p): walk(p)
        case .poop(let p): poop(p)
        case .vomit(let p): vomit(p)
        case .medication(let p): medication(p)
        case .weight(let p): weight(p)
        case .behavior(let p): behavior(p)
        }
    }

    // MARK: - Per type

    private static func meal(_ p: EntryDetails.Meal) -> [Row] {
        var rows: [Row] = []
        if let food = p.foodName { rows.append(Row(label: "Food", value: food)) }
        switch p.amount {
        case .grams(let v): rows.append(Row(label: "Amount", value: "\(number(v)) g"))
        case .cups(let v): rows.append(Row(label: "Amount", value: "\(number(v)) cups"))
        case nil: break
        }
        if let finished = p.finished { rows.append(Row(label: "Finished", value: finished.displayName)) }
        return rows
    }

    private static func walk(_ p: EntryDetails.Walk) -> [Row] {
        var rows: [Row] = []
        if let minutes = p.durationMinutes {
            rows.append(Row(label: "Duration", value: "\(minutes) min"))
        }
        if let km = p.distanceKm {
            rows.append(Row(label: "Distance", value: "\(number(km)) km"))
        }
        if let energy = p.energyLevel {
            rows.append(Row(label: "Energy", value: "\(energy) of 5"))
        }
        return rows
    }

    private static func poop(_ p: EntryDetails.Poop) -> [Row] {
        var rows: [Row] = []
        if let consistency = p.consistency {
            rows.append(Row(label: "Consistency", value: "\(consistency) of 7 (Purina)"))
        }
        if let color = p.color {
            rows.append(Row(label: "Color", value: color.displayName))
        }
        if !p.contents.isEmpty {
            rows.append(Row(label: "Contents", value: list(p.contents.map(\.displayName))))
        }
        return rows
    }

    private static func vomit(_ p: EntryDetails.Vomit) -> [Row] {
        var rows: [Row] = []
        if let appearance = p.appearance {
            rows.append(Row(label: "Appearance", value: appearance.displayName))
        }
        if let times = p.timesInLast24h {
            rows.append(Row(label: "Times in last 24h", value: "\(times)"))
        }
        return rows
    }

    private static func medication(_ p: EntryDetails.Medication) -> [Row] {
        var rows: [Row] = []
        if let name = p.name { rows.append(Row(label: "Name", value: name)) }
        if let dose = p.dose { rows.append(Row(label: "Dose", value: dose)) }
        if let given = p.given { rows.append(Row(label: "Given", value: given ? "Given" : "Skipped")) }
        return rows
    }

    private static func weight(_ p: EntryDetails.Weight) -> [Row] {
        [Row(label: "Weight", value: "\(number(p.kilograms)) kg (\(number(p.pounds)) lb)")]
    }

    private static func behavior(_ p: EntryDetails.Behavior) -> [Row] {
        guard !p.tags.isEmpty else { return [] }
        return [Row(label: "Observed", value: list(p.tags.map(\.displayName)))]
    }

    // MARK: - Helpers

    /// Trims the trailing `.0` so a whole number reads as "250 g", not "250.0 g".
    private static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// `Set` has no order, so anything derived from one gets sorted — otherwise the same entry
    /// renders its contents in a different order on each launch.
    private static func list(_ values: [String]) -> String {
        values.sorted().joined(separator: ", ")
    }
}
