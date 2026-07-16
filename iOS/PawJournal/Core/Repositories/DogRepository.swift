import Foundation
import SwiftData

@MainActor
final class DogRepository: Repository {

    // MARK: - Read

    func allDogs() throws -> [Dog] {
        var descriptor = FetchDescriptor<Dog>(
            predicate: #Predicate { $0.deletedAt == nil },
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        descriptor.relationshipKeyPathsForPrefetching = []
        return try context.fetch(descriptor)
    }

    func dog(id: String) throws -> Dog? {
        let descriptor = FetchDescriptor<Dog>(
            predicate: #Predicate { $0.id == id && $0.deletedAt == nil }
        )
        return try context.fetch(descriptor).first
    }

    // MARK: - Write

    @discardableResult
    func create(
        name: String,
        breed: String? = nil,
        sizeClass: SizeClass,
        sex: String? = nil,
        isNeutered: Bool = false,
        dateOfBirth: Date? = nil,
        approximateAgeMonths: Int? = nil,
        weightKg: Double? = nil,
        conditions: [String] = [],
        medications: [String] = [],
        foodNotes: String? = nil
    ) throws -> Dog {
        let dog = Dog(
            name: name,
            breed: breed,
            sizeClass: sizeClass,
            sex: sex,
            isNeutered: isNeutered,
            dateOfBirth: dateOfBirth,
            approximateAgeMonths: approximateAgeMonths,
            weightKg: weightKg,
            conditions: conditions,
            medications: medications,
            foodNotes: foodNotes
        )
        context.insert(dog)
        enqueue(.dog, dog.id, .upsert)
        try save()
        return dog
    }

    /// Mutate the dog inside `changes`; this handles the sync bookkeeping around it.
    func update(_ dog: Dog, _ changes: (Dog) -> Void) throws {
        changes(dog)
        dog.updatedAt = .now
        dog.syncStateValue = .pendingUpload
        enqueue(.dog, dog.id, .upsert)
        try save()
    }

    /// Records the weight on the profile. The `weight` entry itself is the journal's job —
    /// `JournalRepository.createEntry` calls this so the two never drift (spec §4.3).
    func updateWeight(_ dog: Dog, kilograms: Double) throws {
        try update(dog) { $0.weightKg = kilograms }
    }

    /// Soft delete — a tombstone, so the deletion propagates to other devices (spec §5.1).
    /// The cascade rule doesn't apply here precisely because we never hard-delete; entries
    /// are tombstoned explicitly.
    func delete(_ dog: Dog) throws {
        let now = Date.now
        dog.deletedAt = now
        dog.updatedAt = now
        dog.syncStateValue = .pendingUpload
        enqueue(.dog, dog.id, .delete)

        for entry in dog.entries where entry.deletedAt == nil {
            entry.deletedAt = now
            entry.updatedAt = now
            entry.syncStateValue = .pendingUpload
            enqueue(.entry, entry.id, .delete)
        }
        try save()
    }

    // MARK: - AI boundary

    /// Builds the value type the `AI` module consumes (spec §7.3). Crossing that boundary
    /// with a `@Model` object instead would be a layering violation.
    ///
    /// - Parameter relevantTo: when set, `recentRelevantEntries` is filtered to this type —
    ///   the "3rd loose stool in 24 hours" signal. Passing `nil` includes every recent entry.
    func context(for dog: Dog, relevantTo type: EntryType? = nil, window: TimeInterval = 7 * 24 * 3600) throws -> DogContext {
        let sizeClass = dog.sizeClassValue
        let ageMonths = dog.ageMonths
        let lifeStage = ageMonths.map { LifeStage.derive(ageMonths: $0, sizeClass: sizeClass) } ?? .adult

        let cutoff = Date.now.addingTimeInterval(-window)
        let dogId = dog.id
        var descriptor = FetchDescriptor<JournalEntry>(
            predicate: #Predicate { entry in
                entry.dog?.id == dogId && entry.deletedAt == nil && entry.occurredAt >= cutoff
            },
            sortBy: [SortDescriptor(\.occurredAt, order: .reverse)]
        )
        if let type {
            let raw = type.rawValue
            descriptor.predicate = #Predicate { entry in
                entry.dog?.id == dogId && entry.deletedAt == nil
                    && entry.occurredAt >= cutoff && entry.type == raw
            }
        }

        let recent = try context.fetch(descriptor).map { entry in
            EntrySummary(
                id: entry.id,
                type: entry.typeValue,
                occurredAt: entry.occurredAt,
                details: entry.detailsJSON.flatMap { try? JSONDecoder.pawJournal.decode(EntryDetails.self, from: $0) },
                notes: entry.notes
            )
        }

        return DogContext(
            sizeClass: sizeClass,
            lifeStage: lifeStage,
            ageMonths: ageMonths,
            weightKg: dog.weightKg,
            breed: dog.breed,
            conditions: dog.conditions,
            medications: dog.medications,
            recentRelevantEntries: recent
        )
    }
}
