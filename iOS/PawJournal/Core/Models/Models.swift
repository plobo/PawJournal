import Foundation
import SwiftData

/// SwiftData models, per spec §5.1.
///
/// Rules that hold across every model here:
/// - `id` is generated client-side (UUID string) so an offline-created row has a stable
///   identity before it ever reaches Firebase. Firestore doc IDs == these IDs; no remapping.
/// - Enums are stored as `String` raw values for migration safety.
/// - Deletes are soft (`deletedAt` tombstones) so they propagate to other devices.
/// - Binary media never lives here — only the filename does.

@Model
final class Dog {
    @Attribute(.unique) var id: String
    var name: String
    var breed: String?
    var sizeClass: String
    var sex: String?
    var isNeutered: Bool
    var dateOfBirth: Date?
    /// Used when the date of birth is unknown (rescue dogs, mostly).
    var approximateAgeMonths: Int?
    var weightKg: Double?
    var conditions: [String]
    var medications: [String]
    var foodNotes: String?
    var avatarAssetId: String?

    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    /// Firestore doc id (== id; kept as a distinct field for clarity at the sync boundary).
    var remoteId: String?
    var syncState: String

    @Relationship(deleteRule: .cascade, inverse: \JournalEntry.dog)
    var entries: [JournalEntry] = []

    init(
        id: String = UUID().uuidString,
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
        foodNotes: String? = nil,
        avatarAssetId: String? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.breed = breed
        self.sizeClass = sizeClass.rawValue
        self.sex = sex
        self.isNeutered = isNeutered
        self.dateOfBirth = dateOfBirth
        self.approximateAgeMonths = approximateAgeMonths
        self.weightKg = weightKg
        self.conditions = conditions
        self.medications = medications
        self.foodNotes = foodNotes
        self.avatarAssetId = avatarAssetId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = nil
        self.remoteId = id
        self.syncState = SyncState.pendingUpload.rawValue
    }
}

extension Dog {
    var sizeClassValue: SizeClass {
        get { SizeClass(rawValue: sizeClass) ?? .medium }
        set { sizeClass = newValue.rawValue }
    }

    var syncStateValue: SyncState {
        get { SyncState(rawValue: syncState) ?? .pendingUpload }
        set { syncState = newValue.rawValue }
    }

    /// Prefers a real date of birth; falls back to the approximate age when that's all we have.
    var ageMonths: Int? {
        if let dateOfBirth {
            let months = Calendar.current.dateComponents([.month], from: dateOfBirth, to: .now).month
            return months.map { max(0, $0) }
        }
        return approximateAgeMonths
    }

    var lifeStage: LifeStage? {
        ageMonths.map { LifeStage.derive(ageMonths: $0, sizeClass: sizeClassValue) }
    }
}

@Model
final class JournalEntry {
    @Attribute(.unique) var id: String
    var dog: Dog?
    var type: String
    /// The user-facing timestamp. **All** timeline grouping keys off this, never `createdAt`.
    var occurredAt: Date
    var notes: String?
    var tags: [String]

    /// Type-specific payload. Decoded into `EntryDetails` at the repository boundary.
    var detailsJSON: Data?

    @Relationship(deleteRule: .cascade, inverse: \MediaAsset.entry)
    var media: [MediaAsset] = []

    @Relationship(deleteRule: .cascade, inverse: \AIAnalysis.entry)
    var analyses: [AIAnalysis] = []

    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var syncState: String

    init(
        id: String = UUID().uuidString,
        dog: Dog? = nil,
        type: EntryType,
        occurredAt: Date = .now,
        notes: String? = nil,
        tags: [String] = [],
        detailsJSON: Data? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.dog = dog
        self.type = type.rawValue
        self.occurredAt = occurredAt
        self.notes = notes
        self.tags = tags
        self.detailsJSON = detailsJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = nil
        self.syncState = SyncState.pendingUpload.rawValue
    }
}

extension JournalEntry {
    var typeValue: EntryType {
        get { EntryType(rawValue: type) ?? .other }
        set { type = newValue.rawValue }
    }

    var syncStateValue: SyncState {
        get { SyncState(rawValue: syncState) ?? .pendingUpload }
        set { syncState = newValue.rawValue }
    }
}

@Model
final class MediaAsset {
    @Attribute(.unique) var id: String
    var entry: JournalEntry?
    /// Lives in `Application Support/media/`, **not** in the DB.
    var localFilename: String
    var remoteURL: String?
    var mimeType: String
    var widthPx: Int
    var heightPx: Int
    var byteSize: Int
    var capturedAt: Date
    var uploadState: String
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    init(
        id: String = UUID().uuidString,
        entry: JournalEntry? = nil,
        localFilename: String,
        remoteURL: String? = nil,
        mimeType: String = "image/jpeg",
        widthPx: Int,
        heightPx: Int,
        byteSize: Int,
        capturedAt: Date = .now,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.entry = entry
        self.localFilename = localFilename
        self.remoteURL = remoteURL
        self.mimeType = mimeType
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.byteSize = byteSize
        self.capturedAt = capturedAt
        self.uploadState = UploadState.pending.rawValue
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = nil
    }
}

extension MediaAsset {
    var uploadStateValue: UploadState {
        get { UploadState(rawValue: uploadState) ?? .pending }
        set { uploadState = newValue.rawValue }
    }
}

@Model
final class AIAnalysis {
    @Attribute(.unique) var id: String
    var entry: JournalEntry?
    var mediaAssetId: String
    var subject: String
    /// e.g. "vision-1.2.0+kb-1.0.0+llm-gemini-flash-free" — records which Tier-3 runner
    /// produced the prose, so results stay interpretable (spec §7.7).
    var modelBundleVersion: String
    var resultJSON: Data
    /// Denormalized out of `resultJSON` so the Insights "flagged events" list can query it.
    var urgency: String
    var confidence: Double
    var userFeedback: String?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var syncState: String

    init(
        id: String = UUID().uuidString,
        entry: JournalEntry? = nil,
        mediaAssetId: String,
        subject: AnalysisSubject,
        modelBundleVersion: String,
        resultJSON: Data,
        urgency: Urgency,
        confidence: Double,
        userFeedback: UserFeedback? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.entry = entry
        self.mediaAssetId = mediaAssetId
        self.subject = subject.rawValue
        self.modelBundleVersion = modelBundleVersion
        self.resultJSON = resultJSON
        self.urgency = urgency.rawValue
        self.confidence = confidence
        self.userFeedback = userFeedback?.rawValue
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = nil
        self.syncState = SyncState.pendingUpload.rawValue
    }

    /// Synced, because it's the evaluation dataset for v2 (spec §7.9).
    enum UserFeedback: String, Codable, Sendable {
        case helpful, notHelpful, wrong
    }
}

extension AIAnalysis {
    var syncStateValue: SyncState {
        get { SyncState(rawValue: syncState) ?? .pendingUpload }
        set { syncState = newValue.rawValue }
    }

    var urgencyValue: Urgency {
        get { Urgency(rawValue: urgency) ?? .monitor }
        set { urgency = newValue.rawValue }
    }

    var subjectValue: AnalysisSubject {
        get { AnalysisSubject(rawValue: subject) ?? .stool }
        set { subject = newValue.rawValue }
    }

    var userFeedbackValue: UserFeedback? {
        get { userFeedback.flatMap(UserFeedback.init(rawValue:)) }
        set { userFeedback = newValue?.rawValue }
    }
}

/// One pending mutation, appended in the same transaction as the write it describes (spec §6).
/// Drained FIFO by the sync engine in M4.
@Model
final class OutboxItem {
    @Attribute(.unique) var id: String
    var entityType: String
    var entityId: String
    var operation: String
    var payloadJSON: Data
    var attemptCount: Int
    var lastAttemptAt: Date?
    var lastError: String?
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        entityType: SyncEntityType,
        entityId: String,
        operation: SyncOperation,
        payloadJSON: Data = Data(),
        createdAt: Date = .now
    ) {
        self.id = id
        self.entityType = entityType.rawValue
        self.entityId = entityId
        self.operation = operation.rawValue
        self.payloadJSON = payloadJSON
        self.attemptCount = 0
        self.lastAttemptAt = nil
        self.lastError = nil
        self.createdAt = createdAt
    }
}
