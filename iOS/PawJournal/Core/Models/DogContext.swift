import Foundation

/// The dog profile as a plain value type (spec §7.3).
///
/// This is the **only** shape in which dog data crosses into the `AI` module — never a
/// `@Model` object, which isn't `Sendable` and would drag SwiftData into a leaf module.
///
/// These fields are not cosmetic. They're injected into both the rules engine and the LLM
/// prompt, and they genuinely change the output: a puppy with diarrhea escalates for
/// dehydration risk, a Great Dane retching unproductively is a hard `vetNow`.
struct DogContext: Sendable, Equatable, Codable {
    let sizeClass: SizeClass
    let lifeStage: LifeStage
    let ageMonths: Int?
    let weightKg: Double?
    let breed: String?
    let conditions: [String]
    let medications: [String]
    /// Last 7 days, same entry type. Three loose stools in 24h is a different situation from
    /// one, and the engine must be able to say so. This is the field that makes the journal
    /// and the AI worth having in the same app — don't let it drift to empty.
    let recentRelevantEntries: [EntrySummary]

    init(
        sizeClass: SizeClass,
        lifeStage: LifeStage,
        ageMonths: Int? = nil,
        weightKg: Double? = nil,
        breed: String? = nil,
        conditions: [String] = [],
        medications: [String] = [],
        recentRelevantEntries: [EntrySummary] = []
    ) {
        self.sizeClass = sizeClass
        self.lifeStage = lifeStage
        self.ageMonths = ageMonths
        self.weightKg = weightKg
        self.breed = breed
        self.medications = medications
        self.conditions = conditions
        self.recentRelevantEntries = recentRelevantEntries
    }
}

/// A journal entry flattened for the AI module's consumption.
struct EntrySummary: Sendable, Equatable, Codable, Identifiable {
    let id: String
    let type: EntryType
    let occurredAt: Date
    let details: EntryDetails?
    let notes: String?

    init(id: String, type: EntryType, occurredAt: Date, details: EntryDetails? = nil, notes: String? = nil) {
        self.id = id
        self.type = type
        self.occurredAt = occurredAt
        self.details = details
        self.notes = notes
    }
}

extension EntrySummary {
    func occurred(within interval: TimeInterval, of reference: Date = .now) -> Bool {
        reference.timeIntervalSince(occurredAt) <= interval && occurredAt <= reference
    }
}
