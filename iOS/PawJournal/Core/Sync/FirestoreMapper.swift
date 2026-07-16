import Foundation
import SwiftData

/// Maps `@Model` objects to and from the §5.2 wire DTOs.
///
/// `@MainActor` because it reads `@Model` properties, which are main-actor-bound here. It hands
/// back `Sendable` value types — that boundary is exactly what lets the sync engine be async
/// without a `@Model` object ever touching a network call.
@MainActor
enum FirestoreMapper {

    // MARK: - Local → remote

    static func dto(for dog: Dog) -> DogDTO {
        DogDTO(
            id: dog.id,
            name: dog.name,
            breed: dog.breed,
            sizeClass: dog.sizeClass,
            sex: dog.sex,
            isNeutered: dog.isNeutered,
            dateOfBirth: dog.dateOfBirth,
            approximateAgeMonths: dog.approximateAgeMonths,
            weightKg: dog.weightKg,
            conditions: dog.conditions,
            medications: dog.medications,
            foodNotes: dog.foodNotes,
            avatarAssetId: dog.avatarAssetId,
            createdAt: dog.createdAt,
            updatedAt: dog.updatedAt,
            deletedAt: dog.deletedAt
        )
    }

    /// `nil` when the entry has no dog — an orphan can't be addressed in a schema whose path is
    /// `dogs/{dogId}/entries/{entryId}`, and pushing it would write a doc nothing can find.
    static func dto(for entry: JournalEntry) -> EntryDTO? {
        guard let dogId = entry.dog?.id else { return nil }
        return EntryDTO(
            id: entry.id,
            dogId: dogId,
            type: entry.type,
            occurredAt: entry.occurredAt,
            notes: entry.notes,
            tags: entry.tags,
            details: entry.detailsJSON.flatMap(JSONValue.from(jsonData:)),
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            deletedAt: entry.deletedAt
        )
    }

    static func dto(for asset: MediaAsset) -> MediaDTO? {
        guard let entry = asset.entry, let dogId = entry.dog?.id else { return nil }
        return MediaDTO(
            id: asset.id,
            entryId: entry.id,
            dogId: dogId,
            storagePath: asset.remoteURL,
            mimeType: asset.mimeType,
            byteSize: asset.byteSize,
            widthPx: asset.widthPx,
            heightPx: asset.heightPx,
            capturedAt: asset.capturedAt,
            createdAt: asset.createdAt,
            updatedAt: asset.updatedAt,
            deletedAt: asset.deletedAt
        )
    }

    static func dto(for analysis: AIAnalysis) -> AnalysisDTO? {
        guard let entry = analysis.entry, let dogId = entry.dog?.id else { return nil }
        return AnalysisDTO(
            id: analysis.id,
            entryId: entry.id,
            dogId: dogId,
            mediaAssetId: analysis.mediaAssetId,
            subject: analysis.subject,
            modelBundleVersion: analysis.modelBundleVersion,
            result: JSONValue.from(jsonData: analysis.resultJSON),
            urgency: analysis.urgency,
            confidence: analysis.confidence,
            userFeedback: analysis.userFeedback,
            createdAt: analysis.createdAt,
            updatedAt: analysis.updatedAt,
            deletedAt: analysis.deletedAt
        )
    }

    /// The Cloud Storage path for an asset's bytes (§5.2). Defined in `FirestoreMapperPaths` so
    /// the remote stores can reach it without hopping onto the main actor for a string.
    static func storagePath(dogId: String, assetId: String) -> String {
        FirestoreMapperPaths.storagePath(dogId: dogId, assetId: assetId)
    }

    // MARK: - Remote → local

    /// Applies a remote record onto a local model, creating it if it doesn't exist.
    ///
    /// The caller is responsible for having decided this record *should* win — that's
    /// `ConflictResolver`'s job, not the mapper's.
    static func apply(_ dto: DogDTO, to context: ModelContext) throws {
        let dog = try existing(Dog.self, id: dto.id, in: context) ?? {
            let dog = Dog(id: dto.id, name: dto.name, sizeClass: .medium)
            context.insert(dog)
            return dog
        }()

        dog.name = dto.name
        dog.breed = dto.breed
        dog.sizeClass = dto.sizeClass
        dog.sex = dto.sex
        dog.isNeutered = dto.isNeutered
        dog.dateOfBirth = dto.dateOfBirth
        dog.approximateAgeMonths = dto.approximateAgeMonths
        dog.weightKg = dto.weightKg
        dog.conditions = dto.conditions
        dog.medications = dto.medications
        dog.foodNotes = dto.foodNotes
        dog.avatarAssetId = dto.avatarAssetId
        dog.createdAt = dto.createdAt
        dog.updatedAt = dto.updatedAt
        dog.deletedAt = dto.deletedAt
        // The record now matches the server by definition — that's what taking it means.
        dog.syncStateValue = .synced
        dog.remoteId = dto.id
    }

    static func apply(_ dto: EntryDTO, to context: ModelContext) throws {
        // A pull can deliver an entry before its dog. Rather than drop it, stand the dog up as
        // a tombstone-less placeholder; the dog's own record will fill it in when it arrives.
        let dog = try existing(Dog.self, id: dto.dogId, in: context) ?? {
            let dog = Dog(id: dto.dogId, name: "", sizeClass: .medium)
            context.insert(dog)
            return dog
        }()

        let entry = try existing(JournalEntry.self, id: dto.id, in: context) ?? {
            let entry = JournalEntry(id: dto.id, type: .other)
            context.insert(entry)
            return entry
        }()

        entry.dog = dog
        entry.type = dto.type
        entry.occurredAt = dto.occurredAt
        entry.notes = dto.notes
        entry.tags = dto.tags
        entry.detailsJSON = dto.details?.jsonData
        entry.createdAt = dto.createdAt
        entry.updatedAt = dto.updatedAt
        entry.deletedAt = dto.deletedAt
        entry.syncStateValue = .synced
    }

    static func apply(_ dto: MediaDTO, to context: ModelContext) throws {
        let asset = try existing(MediaAsset.self, id: dto.id, in: context) ?? {
            let asset = MediaAsset(
                id: dto.id,
                localFilename: "\(dto.id).jpg",
                widthPx: dto.widthPx,
                heightPx: dto.heightPx,
                byteSize: dto.byteSize
            )
            context.insert(asset)
            return asset
        }()

        asset.entry = try existing(JournalEntry.self, id: dto.entryId, in: context)
        asset.remoteURL = dto.storagePath
        asset.mimeType = dto.mimeType
        asset.byteSize = dto.byteSize
        asset.widthPx = dto.widthPx
        asset.heightPx = dto.heightPx
        asset.capturedAt = dto.capturedAt
        asset.createdAt = dto.createdAt
        asset.updatedAt = dto.updatedAt
        asset.deletedAt = dto.deletedAt
        // The bytes themselves aren't here yet — only the metadata is. Downloading them lazily
        // on display is a separate concern; `localFilename` may reference a file that doesn't
        // exist on this device.
        asset.uploadStateValue = dto.storagePath == nil ? .pending : .uploaded
    }

    static func apply(_ dto: AnalysisDTO, to context: ModelContext) throws {
        let analysis = try existing(AIAnalysis.self, id: dto.id, in: context) ?? {
            let analysis = AIAnalysis(
                id: dto.id,
                mediaAssetId: dto.mediaAssetId,
                subject: .stool,
                modelBundleVersion: dto.modelBundleVersion,
                resultJSON: Data(),
                urgency: .monitor,
                confidence: 0
            )
            context.insert(analysis)
            return analysis
        }()

        analysis.entry = try existing(JournalEntry.self, id: dto.entryId, in: context)
        analysis.mediaAssetId = dto.mediaAssetId
        analysis.subject = dto.subject
        analysis.modelBundleVersion = dto.modelBundleVersion
        analysis.resultJSON = dto.result?.jsonData ?? Data()
        analysis.urgency = dto.urgency
        analysis.confidence = dto.confidence
        analysis.userFeedback = dto.userFeedback
        analysis.createdAt = dto.createdAt
        analysis.updatedAt = dto.updatedAt
        analysis.deletedAt = dto.deletedAt
        analysis.syncStateValue = .synced
    }

    static func apply(_ record: RemoteRecord, to context: ModelContext) throws {
        switch record {
        case .dog(let dto): try apply(dto, to: context)
        case .entry(let dto): try apply(dto, to: context)
        case .media(let dto): try apply(dto, to: context)
        case .analysis(let dto): try apply(dto, to: context)
        }
    }

    // MARK: - Lookup

    /// One per type rather than one generic function: `#Predicate` has to be translated into a
    /// store query, and it can only do that against a concrete model's key path — a generic
    /// `$0.id` over a protocol compiles but traps at runtime.
    ///
    /// These deliberately do **not** filter `deletedAt == nil`, unlike every repository read
    /// (§5.1). Sync must be able to find a tombstoned row in order to update it; filtering
    /// tombstones out would make a redelivered delete insert a duplicate of the very row it
    /// was trying to remove.

    static func existing(_ type: Dog.Type, id: String, in context: ModelContext) throws -> Dog? {
        var descriptor = FetchDescriptor<Dog>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    static func existing(_ type: JournalEntry.Type, id: String, in context: ModelContext) throws -> JournalEntry? {
        var descriptor = FetchDescriptor<JournalEntry>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    static func existing(_ type: MediaAsset.Type, id: String, in context: ModelContext) throws -> MediaAsset? {
        var descriptor = FetchDescriptor<MediaAsset>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    static func existing(_ type: AIAnalysis.Type, id: String, in context: ModelContext) throws -> AIAnalysis? {
        var descriptor = FetchDescriptor<AIAnalysis>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}
