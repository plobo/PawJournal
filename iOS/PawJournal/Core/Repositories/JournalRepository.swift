import Foundation
import SwiftData

@MainActor
final class JournalRepository: Repository {
    private let dogRepository: DogRepository

    init(context: ModelContext, dogRepository: DogRepository) {
        self.dogRepository = dogRepository
        super.init(context: context)
    }

    // MARK: - Read

    /// Timeline views use `@Query` directly rather than this — the spec mandates a single
    /// query grouped in the view model, so switching Day/Month/Year never re-fetches (§4.2).
    /// This exists for non-view callers (the AI context builder, Insights, export).
    func entries(forDogId dogId: String, type: EntryType? = nil, since: Date? = nil) throws -> [JournalEntry] {
        var descriptor = FetchDescriptor<JournalEntry>(
            sortBy: [SortDescriptor(\.occurredAt, order: .reverse)]
        )
        if let type, let since {
            let raw = type.rawValue
            descriptor.predicate = #Predicate {
                $0.dog?.id == dogId && $0.deletedAt == nil && $0.type == raw && $0.occurredAt >= since
            }
        } else if let type {
            let raw = type.rawValue
            descriptor.predicate = #Predicate {
                $0.dog?.id == dogId && $0.deletedAt == nil && $0.type == raw
            }
        } else if let since {
            descriptor.predicate = #Predicate {
                $0.dog?.id == dogId && $0.deletedAt == nil && $0.occurredAt >= since
            }
        } else {
            descriptor.predicate = #Predicate {
                $0.dog?.id == dogId && $0.deletedAt == nil
            }
        }
        return try context.fetch(descriptor)
    }

    func entry(id: String) throws -> JournalEntry? {
        let descriptor = FetchDescriptor<JournalEntry>(
            predicate: #Predicate { $0.id == id && $0.deletedAt == nil }
        )
        return try context.fetch(descriptor).first
    }

    func details(for entry: JournalEntry) throws -> EntryDetails? {
        guard let data = entry.detailsJSON else { return nil }
        return try JSONDecoder.pawJournal.decode(EntryDetails.self, from: data)
    }

    // MARK: - Write

    /// The quick-add path (spec §4.3) is just this with `details: nil` — one tap, entry
    /// exists, user is unblocked, detail can follow.
    @discardableResult
    func createEntry(
        dog: Dog,
        type: EntryType,
        occurredAt: Date = .now,
        notes: String? = nil,
        tags: [String] = [],
        details: EntryDetails? = nil
    ) throws -> JournalEntry {
        if let details, details.entryType != type {
            throw RepositoryError.detailsTypeMismatch(expected: type, got: details.entryType)
        }

        let entry = JournalEntry(
            dog: dog,
            type: type,
            occurredAt: occurredAt,
            notes: notes,
            tags: tags,
            detailsJSON: try details.map { try JSONEncoder.pawJournal.encode($0) }
        )
        context.insert(entry)
        enqueue(.entry, entry.id, .upsert)

        // A weight entry is the source of truth for the profile's current weight (§4.3).
        if case .weight(let payload) = details {
            try dogRepository.update(dog) { $0.weightKg = payload.kilograms }
        }

        try save()
        return entry
    }

    func update(_ entry: JournalEntry, _ changes: (JournalEntry) -> Void) throws {
        changes(entry)
        entry.updatedAt = .now
        entry.syncStateValue = .pendingUpload
        enqueue(.entry, entry.id, .upsert)
        try save()
    }

    func setDetails(_ details: EntryDetails, on entry: JournalEntry) throws {
        guard details.entryType == entry.typeValue else {
            throw RepositoryError.detailsTypeMismatch(expected: entry.typeValue, got: details.entryType)
        }
        let encoded = try JSONEncoder.pawJournal.encode(details)
        try update(entry) { $0.detailsJSON = encoded }

        if case .weight(let payload) = details, let dog = entry.dog {
            try dogRepository.update(dog) { $0.weightKg = payload.kilograms }
        }
    }

    /// Soft delete (spec §5.1). Cascading to media/analyses is by tombstone, not by SwiftData's
    /// cascade rule, which would hard-delete and break propagation.
    func delete(_ entry: JournalEntry) throws {
        let now = Date.now
        entry.deletedAt = now
        entry.updatedAt = now
        entry.syncStateValue = .pendingUpload
        enqueue(.entry, entry.id, .delete)

        for asset in entry.media where asset.deletedAt == nil {
            asset.deletedAt = now
            asset.updatedAt = now
            enqueue(.media, asset.id, .delete)
        }
        for analysis in entry.analyses where analysis.deletedAt == nil {
            analysis.deletedAt = now
            analysis.updatedAt = now
            analysis.syncStateValue = .pendingUpload
            enqueue(.analysis, analysis.id, .delete)
        }
        try save()
    }
}
