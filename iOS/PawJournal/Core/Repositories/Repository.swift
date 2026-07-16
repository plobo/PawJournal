import Foundation
import SwiftData

/// Shared plumbing for the repository layer.
///
/// Repositories are `@MainActor` and operate on `mainContext`. That's deliberate: `@Model`
/// objects aren't `Sendable`, and the Timeline's `@Query` needs main-actor models anyway
/// (spec §4.2). Bulk work that would jank the UI uses a `@ModelActor` instead and returns
/// value types — see `SeedDataGenerator`.
@MainActor
class Repository {
    let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    /// Appends the outbox item **in the same transaction** as the mutation it describes
    /// (spec §6). No sync engine drains this yet — that's M4 — but recording intent from M1
    /// means no backfill later.
    func enqueue(_ entityType: SyncEntityType, _ entityId: String, _ operation: SyncOperation) {
        context.insert(OutboxItem(entityType: entityType, entityId: entityId, operation: operation))
    }

    func save() throws {
        guard context.hasChanges else { return }
        try context.save()
    }
}

enum RepositoryError: LocalizedError {
    case notFound(String)
    case detailsTypeMismatch(expected: EntryType, got: EntryType)

    var errorDescription: String? {
        switch self {
        case .notFound(let id):
            "No record found with id \(id)."
        case .detailsTypeMismatch(let expected, let got):
            "Entry details of type \(got.rawValue) can't be attached to a \(expected.rawValue) entry."
        }
    }
}

extension JSONEncoder {
    /// Matches the `AnalysisResult` wire contract shared with Android (spec §7.8).
    static let pawJournal: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}

extension JSONDecoder {
    static let pawJournal: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
