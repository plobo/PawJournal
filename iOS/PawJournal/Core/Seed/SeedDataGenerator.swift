import Foundation
import SwiftData

/// Generates fake journal data for development and performance work (spec §M1: 500 entries;
/// §4.2 requires the Timeline to stay smooth at 10,000).
///
/// A `@ModelActor` so bulk inserts run off the main actor and never jank the UI. It returns
/// **value types** (`SeedResult`) rather than model objects, which aren't `Sendable`.
@ModelActor
actor SeedDataGenerator {

    struct SeedResult: Sendable {
        let dogIds: [String]
        let entryCount: Int
    }

    /// Deterministic by default, so a perf run is comparable against the previous one.
    func seed(entriesPerDog: Int = 500, daysBack: Int = 180, seed: UInt64 = 42) throws -> SeedResult {
        var rng = SeedableRandom(seed: seed)
        var dogIds: [String] = []
        var total = 0

        for profile in Self.dogProfiles {
            let dog = Dog(
                name: profile.name,
                breed: profile.breed,
                sizeClass: profile.sizeClass,
                sex: profile.sex,
                isNeutered: true,
                dateOfBirth: Calendar.current.date(byAdding: .month, value: -profile.ageMonths, to: .now),
                weightKg: profile.weightKg,
                conditions: profile.conditions,
                medications: [],
                foodNotes: profile.food
            )
            modelContext.insert(dog)
            dogIds.append(dog.id)

            for _ in 0..<entriesPerDog {
                let type = Self.weightedType(&rng)
                let occurredAt = Self.randomDate(withinDaysBack: daysBack, &rng)
                let entry = JournalEntry(
                    dog: dog,
                    type: type,
                    occurredAt: occurredAt,
                    notes: rng.next(upTo: 5) == 0 ? Self.notes.randomElement(using: &rng) : nil,
                    detailsJSON: try Self.details(for: type, &rng)
                        .map { try JSONEncoder.pawJournal.encode($0) }
                )
                // Seeded rows are pretend-synced; they aren't real user data and shouldn't
                // flood the outbox the first time M4's sync engine comes online.
                entry.syncStateValue = .synced
                modelContext.insert(entry)
                total += 1
            }
            dog.syncStateValue = .synced
        }

        try modelContext.save()
        return SeedResult(dogIds: dogIds, entryCount: total)
    }

    func deleteAll() throws {
        try modelContext.delete(model: JournalEntry.self)
        try modelContext.delete(model: Dog.self)
        try modelContext.delete(model: OutboxItem.self)
        try modelContext.save()
    }

    // MARK: - Fixtures

    private struct Profile {
        let name: String
        let breed: String
        let sizeClass: SizeClass
        let sex: String
        let ageMonths: Int
        let weightKg: Double
        let conditions: [String]
        let food: String
    }

    /// Deliberately spans the size and life-stage range, because those drive the AI rules
    /// (spec §7.3) — a seed set of three medium adults would hide every context bug.
    private static let dogProfiles: [Profile] = [
        Profile(name: "Biscuit", breed: "Golden Retriever", sizeClass: .large, sex: "female",
                ageMonths: 84, weightKg: 29.5, conditions: [], food: "Dry kibble, salmon"),
        Profile(name: "Pip", breed: "Chihuahua", sizeClass: .toy, sex: "male",
                ageMonths: 4, weightKg: 2.1, conditions: [], food: "Puppy wet food"),
        Profile(name: "Moose", breed: "Great Dane", sizeClass: .giant, sex: "male",
                ageMonths: 96, weightKg: 61.0, conditions: ["pancreatitis"], food: "Large-breed senior"),
    ]

    private static let notes = [
        "Seemed a bit off today.",
        "Very energetic on the walk.",
        "Left half the bowl.",
        "Neighbour's dog was over.",
        "New bag of food opened yesterday.",
    ]

    /// Roughly life-shaped: meals and walks dominate, vet visits are rare.
    private static let typeWeights: [(EntryType, Int)] = [
        (.meal, 30), (.walk, 20), (.pee, 12), (.poop, 12), (.water, 6), (.play, 6),
        (.note, 4), (.medication, 3), (.weight, 2), (.behavior, 2), (.grooming, 1),
        (.training, 1), (.vomit, 1), (.vetVisit, 1),
    ]

    private static func weightedType(_ rng: inout SeedableRandom) -> EntryType {
        let total = typeWeights.reduce(0) { $0 + $1.1 }
        var roll = Int(rng.next(upTo: UInt64(total)))
        for (type, weight) in typeWeights {
            roll -= weight
            if roll < 0 { return type }
        }
        return .other
    }

    private static func randomDate(withinDaysBack days: Int, _ rng: inout SeedableRandom) -> Date {
        let secondsBack = rng.next(upTo: UInt64(days) * 24 * 3600)
        return Date.now.addingTimeInterval(-Double(secondsBack))
    }

    private static func details(for type: EntryType, _ rng: inout SeedableRandom) -> EntryDetails? {
        switch type {
        case .meal:
            return .meal(.init(
                foodName: ["Dry kibble", "Wet food", "Chicken and rice"].randomElement(using: &rng),
                amount: .grams(Double(100 + rng.next(upTo: 300))),
                finished: EntryDetails.Meal.Finished.allCases.randomElement(using: &rng)
            ))
        case .walk:
            return .walk(.init(
                durationMinutes: 10 + Int(rng.next(upTo: 50)),
                distanceKm: Double(rng.next(upTo: 40)) / 10.0,
                energyLevel: 1 + Int(rng.next(upTo: 5))
            ))
        case .poop:
            // Mostly normal, occasionally not — the abnormal tail is what the heat strip and
            // the "3rd loose stool in 24h" rule need to have something to find.
            let consistency = rng.next(upTo: 10) < 8 ? 2 + Int(rng.next(upTo: 2)) : 5 + Int(rng.next(upTo: 3))
            return .poop(.init(
                consistency: consistency,
                color: rng.next(upTo: 10) < 9 ? .normalBrown : EntryDetails.Poop.Color.allCases.randomElement(using: &rng),
                contents: rng.next(upTo: 12) == 0 ? [.mucus] : []
            ))
        case .vomit:
            return .vomit(.init(
                appearance: EntryDetails.Vomit.Appearance.allCases.randomElement(using: &rng),
                timesInLast24h: 1 + Int(rng.next(upTo: 2))
            ))
        case .medication:
            return .medication(.init(name: "Apoquel", dose: "16 mg", given: true))
        case .weight:
            return .weight(.init(kilograms: Double(50 + rng.next(upTo: 250)) / 10.0))
        case .behavior:
            return .behavior(.init(tags: Set(
                EntriesBehaviorPool.shuffled(using: &rng).prefix(1 + Int(rng.next(upTo: 2)))
            )))
        default:
            return nil
        }
    }

    /// Excludes the §7.9 red-flag tags. Seed data must never fabricate an emergency — a
    /// developer opening the app to a hard `vetNow` on fake data would learn to ignore it.
    private static let EntriesBehaviorPool: [EntryDetails.Behavior.Tag] = [
        .limping, .scooting, .headShaking, .excessiveLicking, .panting, .hiding, .restlessness,
    ]
}

/// A tiny SplitMix64 so seeded runs are reproducible across processes. `SystemRandomNumberGenerator`
/// can't be seeded, and perf numbers that move because the data moved are worthless.
struct SeedableRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func next(upTo bound: UInt64) -> UInt64 {
        bound == 0 ? 0 : next() % bound
    }
}
